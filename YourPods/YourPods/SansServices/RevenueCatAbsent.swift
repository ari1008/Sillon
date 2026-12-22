import Foundation

// Sillon ne vend rien et n'embarque pas le SDK RevenueCat.
//
// Le code d'origine garde quelques chemins d'achat, qui ne s'activent qu'une fois un compte en ligne connecté.
// Ce fichier déclare les seuls types qu'ils nomment : tout ce qui toucherait à un achat échoue, rien ne part sur
// le réseau, et les fichiers d'origine restent proches de leur version amont.

/// Le client d'achat. Il n'est jamais « configuré » et refuse chaque opération.
// Concurrency-safety: NSObject empêche la vérification, et la classe ne garde aucun état modifiable.
final class Purchases: NSObject, @unchecked Sendable {
    /// L'application n'a pas de boutique.
    struct Unavailable: Error {}

    static let shared = Purchases()
    static var isConfigured: Bool { false }

    weak var delegate: (any PurchasesDelegate)? {
        get { nil }
        set { _ = newValue }
    }
    var appUserID: String { "" }
    var isAnonymous: Bool { true }

    func logIn(_ appUserID: String) async throws -> (customerInfo: CustomerInfo, created: Bool) { throw Unavailable() }
    func logOut() async throws -> CustomerInfo { throw Unavailable() }
    func customerInfo() async throws -> CustomerInfo { throw Unavailable() }
    func customerInfo(fetchPolicy: CacheFetchPolicy) async throws -> CustomerInfo { throw Unavailable() }
    func offerings() async throws -> Offerings { throw Unavailable() }
    func purchase(package: Package) async throws -> PurchaseResultData { throw Unavailable() }
    func restorePurchases() async throws -> CustomerInfo { throw Unavailable() }
}

protocol PurchasesDelegate: AnyObject {
    func purchases(_ purchases: Purchases, receivedUpdated customerInfo: CustomerInfo)
}

enum CacheFetchPolicy: Sendable { case fetchCurrent, cachedOrFetched }

typealias PurchaseResultData = (transaction: Never?, customerInfo: CustomerInfo, userCancelled: Bool)

enum PurchaseVerification: Sendable {
    case notRequested, verified, verifiedOnDevice, failed
    var isVerified: Bool { self == .verified || self == .verifiedOnDevice }
}

final class CustomerInfo: NSObject, Sendable {
    let entitlements: EntitlementInfos
    let requestDate: Date
    let nonSubscriptions: [NonSubscriptionTransaction] = []

    init(entitlements: EntitlementInfos = EntitlementInfos(), requestDate: Date = .distantPast) {
        self.entitlements = entitlements
        self.requestDate = requestDate
    }
}

struct EntitlementInfos: Sendable {
    var active: [String: EntitlementInfo] = [:]
    let verification = PurchaseVerification.notRequested
    subscript(_ identifier: String) -> EntitlementInfo? { active[identifier] }
}

struct EntitlementInfo: Sendable {
    enum Store: Sendable { case appStore, macAppStore }
    enum Ownership: Sendable { case purchased, familyShared }
    let isActive: Bool
    let verification: PurchaseVerification
    let productIdentifier: String
    let store: Store
    let ownershipType: Ownership
    let latestPurchaseDate: Date?
    let isSandbox: Bool
}

struct NonSubscriptionTransaction: Sendable {
    let productIdentifier: String
    let store: EntitlementInfo.Store
    let isSandbox: Bool
    let purchaseDate: Date
    let storeTransactionIdentifier: String
}

struct Offerings: Sendable {
    var all: [String: Offering] = [:]
    var current: Offering? = nil
    func offering(identifier: String) -> Offering? { all[identifier] }
}

struct Offering: Sendable {
    let identifier: String
    let availablePackages: [Package]
    let lifetime: Package?
}

enum PackageType: Sendable { case lifetime, monthly, annual, unknown }

struct Package: Sendable {
    struct Context: Sendable { let offeringIdentifier: String }
    let identifier: String
    let packageType: PackageType
    let presentedOfferingContext: Context
    let storeProduct: StoreProduct
    var localizedPriceString: String { storeProduct.localizedPriceString }
}

struct StoreProduct: Sendable {
    enum ProductType: Sendable { case nonConsumable, autoRenewableSubscription }
    let productIdentifier: String
    let productType: ProductType
    let price: Decimal
    let localizedPriceString: String
    let subscriptionPeriod: SubscriptionPeriod?
}

struct SubscriptionPeriod: Sendable {
    enum Unit: Sendable { case day, week, month, year }
    let value: Int
    let unit: Unit
}

enum PurchaseErrorCode: Sendable {
    case purchaseCancelledError, paymentPendingError, receiptAlreadyInUseError, receiptInUseByOtherSubscriberError
}

extension NSError {
    /// Aucune erreur ne vient d'une boutique.
    var asErrorCode: PurchaseErrorCode? { nil }
}
