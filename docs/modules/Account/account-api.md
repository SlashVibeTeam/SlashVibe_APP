---
kind: reference
---

# What does the App expect from the account API?

The App reads the plan and credits and starts payments through the backend's `/v1/account/*` endpoints; it never talks to the admin console. Entitlement and credit rules are computed only by the admin console, the backend relays them, and the App only displays them. The purchase additions in [Purchase inside the App](#purchase-inside-the-app) are implemented in the App but not yet on the backend: until they are, the App reports each missing piece explicitly as the table there says, and never fills in sample data.

When this page and the backend's account contract disagree, the contract wins and the App follows.

Depends on: [Backend auth](../Auth/backend-auth.md). Implemented by `SlashVibeDomain/Host/Account/`, `SlashVibeInfrastructure/Account/BackendAccountClient.swift`, `SlashVibeApplication/Account/AccountCoordinator.swift` and `SlashVibeApp/Features/Account/`.

## Layers

| Layer | Types | Owns |
|---|---|---|
| Domain | `AccountClient`, `AccountClientError`, `AccountSummary`, `AccountCatalog`, `AccountEntitlements` | The port and the domain shapes |
| Infrastructure | `BackendAccountClient` | Requests, decoding, error translation; auth and the 401 retry belong to `AuthenticatedURLSession` |
| Application | `AccountCoordinator`, `AccountInvoiceRetryOutcome` | One snapshot (each of summary, catalog and invoices with its own load state), the payment commands, and what follows a re-charge |
| App | `AccountActivityBinding`, `PlansDialog`, `AccountPaymentPageLayout`, `AccountCheckoutPage`, `AccountUpgradePage`, `AccountPaymentDialog`, `BillingAddressDialog`, `AccountStripeFormView`, Settings › Account / Billing | When to refresh, display, the Stripe form |
| App (fake) | `PreviewAccountClient` | Previews and tests, Debug builds only (not compiled into Release); a Debug build switches to it with the preference `account.preview.useFake` |

## Endpoints

| Endpoint | Used for |
|---|---|
| `GET /v1/account/summary` | Sidebar credits ring, status panel, Settings › Account / Billing, "current" and upgrade options in the plans dialog |
| `GET /v1/account/catalog` | Prices and selling points in the plans dialog and Billing (configured in the admin console, English only) |
| `POST /v1/account/checkout` `{sku}` | First purchase; returns `uiMode`, `sessionId`, `clientSecret`, `publishableKey` |
| `GET /v1/account/checkout/{sessionId}` | Checks `status` after the form completes |
| `POST /v1/account/subscription/{cancel,resume,upgrade}` | Cancel at period end, resume, upgrade (a form comes back with `requires_action`) |
| `POST /v1/account/payment-method/{setup,confirm}` | Change card; `confirm` returns the past-due invoices the backend retried |
| `GET /v1/account/invoices?limit=20&startingAfter=<id>` | Billing's receipts; with `hasMore`, "Load more" pages from the id of the last loaded invoice |
| `POST /v1/account/invoices/retry` | "Retry" after a failed renewal: charge the current card again |
| `POST /v1/account/billing-address` | Edit the billing address |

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

### Entitlements

Whether a feature is on and what a limit is are read only through `AccountCoordinator.Snapshot.feature(_:)` / `limit(_:)` (backed by `AccountEntitlements`), never inferred from the plan name. The answer is `known(value)` or `unknown`: an unreadable summary, a missing key or a wrong type are all `unknown`, and gating must not treat `unknown` as off or 0.

Settings › Account › Features lists every feature and limit the backend sends, unknown keys under their raw name; an unreadable row says "unavailable". Each row shows the value the backend sent, in the normal style.

### Catalog

Plans keep their tier order and carry strike-through prices. The plan badge draws one slash for `lite` and two for `pro`; any other paid key draws none, so a new tier needs the App updated too. The plans dialog makes the top paid tier (Pro) the hero and puts the other paid tiers (Lite) in the right column, with the Monthly / Yearly switch at the top right; Free is not a column and appears only in the credits comparison and in "Current: …". Each hero row shows the current plan's value for the same highlight `key`; the per-tier credits bars need `credits` on every tier and are not drawn if any tier lacks it.

### Checkout and activation

After the form reports completion the App checks the checkout result, then re-reads the summary every 2 seconds for up to 30 seconds until a paid subscription appears. On timeout it says payment was received and the plan is taking longer to activate, and never claims success. When the checkout result cannot be read, or the backend does not report the session `complete`, the result is unknown ([Errors and refresh](#errors-and-refresh)): the App never says payment was received. In every case the form stays locked once Stripe has confirmed the payment, so the page never takes a second payment. The backend's Stripe webhook grants the entitlements.

### Upgrade

Upgradeable SKUs come only from the summary's `upgradeOptions`; the App never compares prices itself, and never offers a downgrade. While a subscription is past due (`past_due` / `unpaid`) the plans dialog shows no purchase button. While an upgrade waits for bank verification (`pendingUpgrade`; the sandbox showed `upgradeOptions` unchanged meanwhile), the buttons stay and the dialog says to choose the same plan and billing period again, since the summary does not say which SKU is pending: the backend answers `upgrade` to the pending SKU with `requires_action` and a new verification form, and another SKU with 409 `UPGRADE_PENDING`. The backend's error table lists only `UPGRADE_PENDING` for a pending upgrade; the re-sent form is its measured behaviour (sandbox, 2026-12-10). Stripe drops an unverified upgrade after about 23 hours. An upgrade, monthly to yearly included, opens the same full-window payment page as a first purchase, `AccountUpgradePage`: the left column shows the new plan price, credits, the renewal after it and the proration; the right column takes no card entry and shows the bound card instead (brand, last four and expiry from the summary's `subscription.paymentMethod`; an unreadable card says the card details are temporarily unavailable). `upgrade` is called only on "Confirm upgrade"; to use another card the user changes it in Billing first. The backend offers no preview of the prorated charge ([Backend rules](#backend-rules)), so the page states the rule instead of an amount: the new plan's full price minus the unused part of the current plan, charged at once, plus tax. The renewal row shows the new price per period and no date, because the backend restarts the billing cycle on the day of the upgrade (confirmed, [Backend rules](#backend-rules)). No new backend endpoint is needed.

### Change card and failed renewals

A subscription in `past_due` / `unpaid` is suspended for non-payment: its paid entitlements end that day. "Renewal failed" depends only on the subscription status; "back on Free" is said only when `plan.key == "free"`. When a gift period or a support extension also applies, the tier stays (`plan.source` is `gift` / `manual`) and the App says that tier is currently provided by it (`AccountSummary.renewalFailure`).

Billing's notice offers "Retry" as the primary action and "Change card" beside it (a full-window page; saving lets `confirm` charge at once); the plans dialog offers only "Change card". Changing the card is always available from the payment-method row and charges nothing that day (`AccountCardUpdate`). `confirm` and retry return every past-due invoice the backend retried, each `paid`, `failed`, `requires_action` with a client secret, or `unknown` (the backend could not tell whether it charged, or another retry holds the invoice). The App reads them into a closed set (`AccountRetriedInvoice.Status`; `requires_action` without a secret is unknown, any other status a malformed response) and decides what follows (`AccountInvoiceRetryOutcome`):

- One needs bank verification: the verification form opens for the first such invoice. Once the bank verifies it, the coordinator re-reads the summary every 2 seconds for up to 30 seconds and reports success only when the subscription is no longer `past_due` / `unpaid`; a summary still past due when the wait runs out may only be late, so that result, like an unreadable summary, is unknown. The receipts never decide this. When the retry also left another invoice declined or awaiting verification, this one verification cannot settle the bill, so the App says it is still unpaid without waiting. The dialog cannot be closed while it waits.
- None needs verification and all were paid: the same wait applies, because the summary follows the webhook a few seconds behind the charge. Success is reported only once the subscription is no longer `past_due` / `unpaid`, so Billing has already dropped the failed-renewal notice when the success message appears; a wait that runs out is unknown. The card page stays locked while it waits, and so do Billing's buttons after "Retry".
- None needs verification but one is `unknown`: the result is not known yet, check Billing later — never a decline.
- None needs verification and one was declined: the card changed (or the retry ran) but the past-due invoice is still unpaid.

Whether the account is past due is `renewalFailure` alone, never the receipts: an open invoice left by a subscription that was cancelled after failed retries stays in the receipts but is never charged again. The card page after a failed renewal therefore names the paused plan and says that saving charges the failed renewal again; it shows no amount, because which invoices the backend charges is its rule and it sends no total ([Backend rules](#backend-rules)).

### Receipts and billing address

A receipt row is "date · description · amount · download". The description is built from `billingReason` and `planKey`; the status reads unpaid, void, pending or unknown, never Stripe's raw code; the amount is what was paid, or what is due (tax included) when unpaid. An invoice with an empty PDF has no download. Under the payment method sits "Billing address · Edit"; an unreadable address says "unavailable", not "none". A gift period or support extension shows its end date and that it then turns into Free with no automatic charge.

### Errors and refresh

- **Unknown is not a value.** When the summary fails (503 `ACCOUNT_UNAVAILABLE`, offline, signed out) the credits read "unavailable", "offline" or "sign in to view", the plan badge is not drawn and Upgrade is hidden; never 0 or Free. A failed refresh drops the previous data instead of showing it; a refresh cancelled because the screen that started it closed is not a failure and leaves what was shown.
- **401** is retried once by `AuthenticatedURLSession` after a token refresh; a second 401 shows "sign in to view".
- **Stale catalog or subscription.** A payment action that returns `ALREADY_SUBSCRIBED`, `SKU_UNAVAILABLE`, `UPGRADE_PENDING`, `SUBSCRIPTION_PAST_DUE`, `UPGRADE_NOT_ALLOWED`, `SKU_NOT_FOUND` or `INVALID_REQUEST` makes `AccountCoordinator` re-read the summary and catalog before the error reaches the UI.
- **Result unknown.** A 5xx, a transport failure, or a 2xx whose body cannot be read from `upgrade`, `confirm` or retry is `resultUnknown`, and so is any failure to read the checkout result after the form completes, or a session the backend does not report `complete`: the coordinator re-reads the summary and invoices and the UI says the result is not known yet, check Billing later — neither success nor failure. 503 `ACCOUNT_UNAVAILABLE` from `upgrade`, `confirm` or retry is still a definite failure, and so is a 5xx from `checkout`, which only creates a session. A response from them that lacks the publishable key is a definite failure too (`paymentFormUnavailable`), after which the summary is re-read.
- **Cancel and resume** read only the status code. The summary, the state shown, follows the backend's webhook a few seconds later, so the coordinator re-reads it every 2 seconds for up to 30 seconds until it shows the change, with the buttons locked and the page saying it is updating; when the wait runs out the page says the change is made but not shown yet.
- **When to refresh:** after sign-in, after each voice usage record is stored (2-second debounce), when the plans dialog or Settings opens, and on `QUOTA_EXHAUSTED`, the device tutorial included. Signing out clears all account data.

### Purchase inside the App

Payment happens entirely in the App. The rows below are what the App needs from the backend beyond the sections above; prices exclude tax, and tax is added at checkout from the billing address (Stripe Tax).

| Item | Endpoint or field | Content | When missing, the App |
|---|---|---|---|
| Checkout Elements | Checkout session as Checkout Elements | `ui_mode: "elements"` on the same Stripe API version as the `js.stripe.com` build the App loads, automatic tax, required billing address, card only, the existing customer. Response adds `uiMode: "elements"`; a required `return_url` is `https://app.slashvibe.ai/account-form/return` and is never followed for cards | `uiMode` other than `elements`: `paymentFormUnavailable`; the old embedded checkout is not loaded |
| Invoice retry | `POST /v1/account/invoices/retry` | Retries the past-due invoices on the default card ([Backend rules](#backend-rules)); `{retriedInvoices, publishableKey}`, the key present at least when one needs verification; 409 `NO_OPEN_INVOICE` when there is none | Other errors say the retry is unavailable, never success |
| Billing address in the summary | summary `billingAddress`, `billingAddressStatus` | `{line1, line2, city, state, postalCode, country}` or `null`; status `ok` / `none` / `unknown` | Treated as `unknown`; "Edit" stays available |
| Billing address update | `POST /v1/account/billing-address` | Body as `billingAddress`, answers `{billingAddress}`; 400 `INVALID_REQUEST` for an invalid address | Server error shown, address unchanged |
| Plan end date | summary `plan.expiresAt` | End of a gift period or support extension; `null` for paid and Free | "End date unavailable"; no default |
| Invoice plan | invoice `planKey` | The plan the invoice charged, or `null` | Description without the plan name |
| Tier credits and row keys | catalog plan `credits`, highlight `key` | Monthly credits per tier (Free included); a stable row key shared across tiers, equal to the entitlement key when the row is one | No credits bars; no "Current: …" comparison |
| Payment action timeout | `upgrade`, `confirm`, invoice retry | Payment actions get at least 20 seconds; a timeout answers 504 `ACCOUNT_RESULT_UNKNOWN` | 5xx from `upgrade`, `confirm`, retry is "result unknown" ([Errors and refresh](#errors-and-refresh)) |

### Backend rules

What the App relies on beyond the contract, checked against the backend's code and the Stripe sandbox (2026-12-10):

| Rule | Status | What the App does |
|---|---|---|
| An upgrade invoices at once (`proration_behavior=always_invoice`) and restarts the billing cycle that day (`billing_cycle_anchor=now`): the next renewal is one period after the upgrade, and the charge is the new plan's full price minus the unused part of the current plan | Confirmed | The upgrade page states the proration rule and shows no renewal date |
| `confirm` and retry charge only open invoices of the current, serving subscription that Stripe has already tried to collect, upgrade invoices excluded; `uncollectible` invoices and those of a cancelled subscription are never charged again | Confirmed | Past due is read from `renewalFailure`, not from the receipts |
| The total past due, or the list of invoices a retry would charge (in the summary or the card setup response) | Not provided; requested from the backend | The card page shows no amount |
| A preview of the prorated upgrade charge (`GET /v1/account/subscription/upgrade-preview?sku=`, reserved) | Not provided | The upgrade page states the proration rule instead of an amount |
| The SKU of an upgrade waiting for verification (summary `subscription.pendingUpgradeSku`) | Not provided; requested from the backend | The plans dialog asks the user to choose the same plan and billing period again |

## Speech quota gate

When a session starts with no credits left, the backend's speech service ends it with `QUOTA_EXHAUSTED` ([ASR and polish WebSocket protocol](../VoiceInput/speech-websocket-protocol.md#errors-and-timeouts)). The voice capsule says the credits are used up and promises no upgrade, the App re-reads the summary, and no notification is posted: the sidebar shows a credits card at the bottom left (Free: trial credits used up with Upgrade; paid: the reset time, with Upgrade when the summary's `upgradeOptions` is not empty, monthly to yearly included).

## Stripe form

`AccountStripeFormView` loads the bundled `Resources/Account/AccountStripeForm.html` in a `WKWebView`, rendered by Stripe.js on the same API version the backend uses ("Checkout Elements" under [Purchase inside the App](#purchase-inside-the-app)). First purchase and card change are the full-window `AccountCheckoutPage`: the App draws the amount summary on the left (dark in both appearances), the Stripe form sits on white on the right, styled with the Appearance API, card payments only. The skeleton, `AccountPaymentPageLayout`, is shared with the upgrade page. The web page fills the whole right column and places the form by `inset`, so the form scrolls from anywhere in the column; the page draws no scroll bar.

| Mode | Used for | Stripe.js |
|---|---|---|
| `checkout` | First purchase | Checkout Elements with Payment and Billing Address Elements, `confirm({redirect: "if_required"})`; the session's `change` event sends subtotal, tax and total to the summary column (tax reads "calculated from billing address" while the address is pending; without automatic tax the total shows directly) |
| `setup` | Change card | Payment Element and `confirmSetup({redirect: "if_required"})` |
| `action` | Bank verification for an upgrade or retried charge (dialog) | `handleNextAction` |

- The Stripe sandbox adds a test-assistant badge in the bottom-right corner (production has none); `developerTools.assistant.enabled: false` at initialization turns it off so sandbox acceptance matches production. Card brand icons and Link (one-click checkout) inside the form are rendered by Stripe; whether Link appears is set in the payment-method configuration the backend uses to create the session, not in the App.
- Errors the user can fix (declined card, incomplete address) show in the form and keep the page open; only a form that fails to load reports a payment form error.
- Card numbers are typed only into Stripe's iframe and never pass through the page, the App or the backend. `clientSecret` reaches the page only through a JavaScript call; it is never stored or logged.
- The page loads with `https://app.slashvibe.ai/account-form/` as its document origin (the `baseURL` of `loadHTMLString`) and sends no request to it; postMessage between Stripe.js and its iframes needs a non-empty origin.
- The main frame may navigate only to the page itself and `stripe.com` / `stripe.network` / `stripecdn.com`; subframes may load any https page (3-D Secure pages are hosted by the card issuer). Other links open in the default browser. Website data uses a non-persistent store.
