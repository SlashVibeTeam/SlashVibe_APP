import Foundation

/// The current account's plan, credits for this period, and subscription overview (`GET /app/v1/account/summary`).
/// Entitlements and credits are computed only by the backend; the app displays them and never derives them. Fields
/// follow docs/modules/Account/account-api.md "Conventions and optional fields": a missing value is null, so display
/// fields may be nil and the UI shows "unknown"; `plan.key` and `credits` decide the tier and the credits, so a missing
/// one is treated as a corrupt response.
/// `features` / `limits` go into ``AccountEntitlements``: an unknown key or value type drops only that entry, not
/// the whole summary.
public struct AccountSummary: Sendable, Equatable, Decodable {
    public struct Plan: Sendable, Equatable, Codable {
        public let key: String
        public let name: String?
        /// Where the tier comes from: `paid` subscription, `gift` automatic grant period, `manual` extension by
        /// support, `free` no entitlement; unknown values are kept as is.
        public let source: String?
        /// When the gift period or support extension ends. nil for paid and Free;
        /// for `gift` / `manual`, nil means it could not be read.
        public let expiresAt: Date?

        public init(key: String, name: String?, source: String?, expiresAt: Date? = nil) {
            self.key = key
            self.name = name
            self.source = source
            self.expiresAt = expiresAt
        }

        public var isFree: Bool { key == "free" }
    }

    public struct Credits: Sendable, Equatable, Codable {
        public let total: Int
        public let used: Int
        public let planRemaining: Int
        public let extraRemaining: Int
        public var planFraction: Double? {
            guard total > 0 else { return nil }
            return min(1, max(0, Double(planRemaining) / Double(total)))
        }

        public let remaining: Int
        public let exhausted: Bool
        public let periodStart: Date
        public let nextResetAt: Date

        public init(total: Int, used: Int, planRemaining: Int, extraRemaining: Int,
                    remaining: Int, exhausted: Bool, periodStart: Date, nextResetAt: Date) {
            self.total = total
            self.used = used
            self.planRemaining = planRemaining
            self.extraRemaining = extraRemaining
            self.remaining = remaining
            self.exhausted = exhausted
            self.periodStart = periodStart
            self.nextResetAt = nextResetAt
        }
    }

    public struct PaymentCard: Sendable, Equatable, Codable {
        public let brand: String
        public let last4: String
        public let expMonth: Int
        public let expYear: Int

        public init(brand: String, last4: String, expMonth: Int, expYear: Int) {
            self.brand = brand
            self.last4 = last4
            self.expMonth = expMonth
            self.expYear = expYear
        }
    }

    /// The default card behind a subscription: the same three states as the billing address. `unknown` is never
    /// shown as "no card".
    public enum PaymentMethodState: Sendable, Equatable {
        case known(PaymentCard)
        case none
        case unknown

        public var card: PaymentCard? {
            if case .known(let card) = self { return card }
            return nil
        }
    }

    public struct Subscription: Sendable, Equatable, Decodable {
        /// Stripe subscription status, passed through as is (`active` / `past_due` / `unpaid` …).
        public let status: String
        public let sku: String?
        /// `month` / `year`.
        public let interval: String?
        public let cancelAtPeriodEnd: Bool
        public let currentPeriodStart: Date?
        public let currentPeriodEnd: Date?
        /// The SKUs the backend says the user can upgrade to now; the backend enforces upgrade-only, the app never
        /// compares prices.
        public let upgradeOptions: [String]
        public let pendingUpgrade: Bool
        public let paymentMethod: PaymentMethodState

        public init(status: String, sku: String?, interval: String?, cancelAtPeriodEnd: Bool,
                    currentPeriodStart: Date?, currentPeriodEnd: Date?, upgradeOptions: [String],
                    pendingUpgrade: Bool, paymentMethod: PaymentMethodState) {
            self.status = status
            self.sku = sku
            self.interval = interval
            self.cancelAtPeriodEnd = cancelAtPeriodEnd
            self.currentPeriodStart = currentPeriodStart
            self.currentPeriodEnd = currentPeriodEnd
            self.upgradeOptions = upgradeOptions
            self.pendingUpgrade = pendingUpgrade
            self.paymentMethod = paymentMethod
        }

        /// The renewal charge failed (`past_due` / `unpaid`): paid entitlements stop. What the tier becomes is
        /// ``AccountSummary/renewalFailure``.
        public var paymentFailed: Bool { status == "past_due" || status == "unpaid" }

        private enum CodingKeys: String, CodingKey {
            case status, sku, interval, cancelAtPeriodEnd, currentPeriodStart, currentPeriodEnd, upgradeOptions,
                 pendingUpgrade, paymentMethod, paymentMethodStatus
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            status = try container.decode(String.self, forKey: .status)
            sku = try container.decodeIfPresent(String.self, forKey: .sku)
            interval = try container.decodeIfPresent(String.self, forKey: .interval)
            cancelAtPeriodEnd = try container.decode(Bool.self, forKey: .cancelAtPeriodEnd)
            currentPeriodStart = try container.decodeIfPresent(Date.self, forKey: .currentPeriodStart)
            currentPeriodEnd = try container.decodeIfPresent(Date.self, forKey: .currentPeriodEnd)
            upgradeOptions = try container.decode([String].self, forKey: .upgradeOptions)
            pendingUpgrade = try container.decode(Bool.self, forKey: .pendingUpgrade)
            // account-api.md "Conventions and optional fields": `paymentMethodStatus` is `ok` / `none` / `unknown`.
            // A card that does not decode, or `ok` without a card, cannot be read; with no status, no card means none.
            let cardPresent = (try? container.decodeNil(forKey: .paymentMethod)) == false
            let card = try? container.decodeIfPresent(PaymentCard.self, forKey: .paymentMethod)
            let status = try? container.decodeIfPresent(String.self, forKey: .paymentMethodStatus)
            switch (status, card) {
            case ("none", _): paymentMethod = .none
            case ("unknown", _): paymentMethod = .unknown
            case (_, .some(let card)): paymentMethod = .known(card)
            case (nil, nil): paymentMethod = cardPresent ? .unknown : .none
            default: paymentMethod = .unknown
            }
        }
    }

    /// Billing address (the Stripe customer address; renewal tax is computed from it). `country` is a two-letter
    /// country code.
    public struct BillingAddress: Sendable, Equatable, Codable {
        public let line1: String?
        public let line2: String?
        public let city: String?
        public let state: String?
        public let postalCode: String?
        public let country: String?

        public init(line1: String?, line2: String?, city: String?, state: String?, postalCode: String?,
                    country: String?) {
            self.line1 = line1
            self.line2 = line2
            self.city = city
            self.state = state
            self.postalCode = postalCode
            self.country = country
        }
    }

    /// Result of reading the billing address: `unknown` when the backend omits the field or fails to read Stripe;
    /// never shown as "no address".
    public enum BillingAddressState: Sendable, Equatable {
        case known(BillingAddress)
        case none
        case unknown
    }

    public struct GiftPurchase: Sendable, Equatable, Decodable {
        public enum Status: String, Sendable, Decodable {
            case scheduled, unknown
            case paymentPending = "payment_pending"
        }

        public let sku: String
        public let startsAt: Date
        public let status: Status

        public init(sku: String, startsAt: Date, status: Status) {
            self.sku = sku
            self.startsAt = startsAt
            self.status = status
        }

        public func confirms(sku: String, startsAt: Date) -> Bool {
            status == .scheduled && self.sku == sku && self.startsAt == startsAt
        }

        public func canCancel(at date: Date) -> Bool {
            status != .paymentPending && startsAt > date
        }
    }

    public enum Purchase: Equatable, Sendable {
        case checkout
        case reserve(startsAt: Date)
        case upgrade
    }

    /// A reservation blocks any second purchase even after the gift ends while payment is pending.
    public func purchase(planKey: String, sku: String) -> Purchase? {
        guard giftPurchase == nil, planKey != "free" else { return nil }
        if let subscription {
            guard plan.source != "manual", !subscription.paymentFailed,
                  subscription.upgradeOptions.contains(sku) else { return nil }
            return .upgrade
        }
        switch plan.source {
        case "manual":
            guard let end = plan.expiresAt else { return nil }
            return .reserve(startsAt: end)
        case "gift", "free":
            return planKey == plan.key ? nil : .checkout
        default: return nil
        }
    }

    public let giftPurchase: GiftPurchase?
    public let plan: Plan
    public let credits: Credits
    public let subscription: Subscription?
    public let entitlements: AccountEntitlements
    public let billingAddress: BillingAddressState

    /// Where the user stands right now after a failed renewal charge.
    public enum RenewalFailure: Sendable, Equatable {
        /// Paid entitlements have ended; the user is back on Free.
        case backToFree
        /// A gift period or support extension is still active, so the current tier is not Free; `source` is passed
        /// through (`gift` / `manual` / other or nil).
        case coveredByPlan(name: String?, source: String?)
    }

    /// "Charge failed" depends only on the subscription status; "back to Free" holds only when the current tier
    /// really is Free. A gift period or support extension keeps the tier as is
    /// (account-api.md "Change card and failed renewals").
    public var renewalFailure: RenewalFailure? {
        guard subscription?.paymentFailed == true else { return nil }
        return plan.isFree ? .backToFree : .coveredByPlan(name: plan.name, source: plan.source)
    }

    public init(plan: Plan, credits: Credits, subscription: Subscription?, entitlements: AccountEntitlements,
                billingAddress: BillingAddressState = .unknown, giftPurchase: GiftPurchase? = nil) {
        self.giftPurchase = giftPurchase
        self.plan = plan
        self.credits = credits
        self.subscription = subscription
        self.entitlements = entitlements
        self.billingAddress = billingAddress
    }

    private enum CodingKeys: String, CodingKey {
        case plan, credits, subscription, giftPurchase, features, limits, billingAddress, billingAddressStatus
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        giftPurchase = try container.decodeIfPresent(GiftPurchase.self, forKey: .giftPurchase)
        plan = try container.decode(Plan.self, forKey: .plan)
        credits = try container.decode(Credits.self, forKey: .credits)
        subscription = try container.decodeIfPresent(Subscription.self, forKey: .subscription)
        let features = try container.decodeIfPresent([String: EntitlementValue].self, forKey: .features) ?? [:]
        let limits = try container.decodeIfPresent([String: EntitlementValue].self, forKey: .limits) ?? [:]
        entitlements = AccountEntitlements(features: features.compactMapValues(\.bool),
                                           limits: limits.compactMapValues(\.int))
        // The address fields are added by the backend
        // (account-api.md "Purchase inside the App", row "Billing address in the summary"):
        // a missing status, an unknown status or an undecodable address all mean unknown.
        let address = try? container.decodeIfPresent(BillingAddress.self, forKey: .billingAddress)
        switch try? container.decodeIfPresent(String.self, forKey: .billingAddressStatus) {
        case "ok": billingAddress = address.map { .known($0) } ?? .unknown
        case "none": billingAddress = .none
        default: billingAddress = .unknown
        }
    }

    /// A single features / limits value: only booleans and integers are recognised; anything else (string, object,
    /// null, decimal) is unknown.
    private enum EntitlementValue: Decodable {
        case bool(Bool)
        case int(Int)
        case other

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let value = try? container.decode(Bool.self) {
                self = .bool(value)
            } else if let value = try? container.decode(Int.self) {
                self = .int(value)
            } else {
                self = .other
            }
        }

        var bool: Bool? { if case .bool(let value) = self { value } else { nil } }
        var int: Int? { if case .int(let value) = self { value } else { nil } }
    }
}
