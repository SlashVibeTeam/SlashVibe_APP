import Foundation

/// The plan catalog for the plans page (`GET /app/v1/account/catalog`). Plan names, highlights, SKUs and current prices
/// are all configured on the backend; the copy is English only.
/// Fields: docs/modules/Account/account-api.md "Catalog".
public struct AccountCatalog: Sendable, Equatable, Codable {
    public struct Highlight: Sendable, Equatable, Codable {
        public let text: String
        /// false means "this tier does not have it"; used for the comparison view.
        public let included: Bool
        /// Stable identifier of this row, the same key for the same row in every tier; when the row stands for an
        /// entitlement it is the key in the summary's `features` / `limits` (account-api.md "Purchase inside the App",
        /// row "Tier credits and row keys"). nil when the backend does not send it: no cross-tier comparison, and no
        /// way to tell whether the App implements it.
        public let key: String?

        public init(text: String, included: Bool, key: String? = nil) {
            self.text = text
            self.included = included
            self.key = key
        }
    }

    public struct Price: Sendable, Equatable, Codable {
        public let sku: String
        /// `month` or `year`.
        public let interval: String
        public let currency: String
        /// In the smallest currency unit (cents).
        public let unitAmount: Int
        /// Struck-through original price, in the smallest currency unit.
        public let compareAtAmount: Int?

        public init(sku: String, interval: String, currency: String, unitAmount: Int, compareAtAmount: Int?) {
            self.sku = sku
            self.interval = interval
            self.currency = currency
            self.unitAmount = unitAmount
            self.compareAtAmount = compareAtAmount
        }

        public var isYearly: Bool { interval == "year" }
    }

    public struct Plan: Sendable, Equatable, Codable, Identifiable {
        public let key: String
        public let name: String
        /// Plan badge, such as "Recommended".
        public let badge: String?
        public let highlights: [Highlight]
        public let prices: [Price]
        /// Monthly credits of this tier (account-api.md "Purchase inside the App", row "Tier credits and row keys");
        /// nil when the backend does not send them.
        public let credits: Int?

        public init(key: String, name: String, badge: String?, highlights: [Highlight], prices: [Price],
                    credits: Int? = nil) {
            self.credits = credits
            self.key = key
            self.name = name
            self.badge = badge
            self.highlights = highlights
            self.prices = prices
        }

        public var id: String { key }
        public var isFree: Bool { key == "free" }

        public func highlight(key: String) -> Highlight? { highlights.first { $0.key == key } }
        public var includesFreeDictation: Bool {
            highlight(key: AccountFeature.proDictationFree.rawValue)?.included == true
        }

        public var monthly: Price? { prices.first { $0.interval == "month" } }
        public var yearly: Price? { prices.first(where: \.isYearly) }
    }

    /// Tiers from lowest to highest, which is also the display order.
    public let plans: [Plan]

    public init(plans: [Plan]) {
        self.plans = plans
    }

    public func plan(key: String) -> Plan? { plans.first { $0.key == key } }

    public func price(sku: String) -> (plan: Plan, price: Price)? {
        for plan in plans {
            if let price = plan.prices.first(where: { $0.sku == sku }) { return (plan, price) }
        }
        return nil
    }
}
