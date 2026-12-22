import Foundation
@testable import YourPods

// Les tests d'origine fabriquent leurs données avec les constructeurs du SDK RevenueCat, que Sillon n'embarque pas.
// Ces extensions les reproduisent sur les types de `RevenueCatAbsent.swift`.

typealias PresentedOfferingContext = Package.Context
enum FixturePeriod { case normal }

extension EntitlementInfo {
    init(identifier: String, isActive: Bool, willRenew: Bool, periodType: FixturePeriod, store: Store,
         productIdentifier: String, isSandbox: Bool, ownershipType: Ownership, verification: PurchaseVerification = .notRequested) {
        self.init(isActive: isActive, verification: verification, productIdentifier: productIdentifier, store: store,
                  ownershipType: ownershipType, latestPurchaseDate: nil, isSandbox: isSandbox)
    }
}

extension EntitlementInfos {
    init(entitlements: [String: EntitlementInfo]) { self.init(active: entitlements.filter(\.value.isActive)) }
}

extension CustomerInfo {
    convenience init(entitlements: EntitlementInfos, allPurchasedProductIds: Set<String> = [], requestDate: Date, firstSeen: Date,
                     originalAppUserId: String) {
        self.init(entitlements: entitlements, requestDate: requestDate)
    }
}

struct TestStoreProduct {
    let localizedTitle: String
    let price: Decimal
    let currencyCode: String
    let localizedPriceString: String
    let productIdentifier: String
    let productType: StoreProduct.ProductType
    let localizedDescription: String
    let locale: Locale

    func toStoreProduct() -> StoreProduct {
        StoreProduct(productIdentifier: productIdentifier, productType: productType, price: price,
                     localizedPriceString: localizedPriceString, subscriptionPeriod: nil)
    }
}

extension Package {
    init(identifier: String, packageType: PackageType, storeProduct: StoreProduct, presentedOfferingContext: Context, webCheckoutUrl: URL?) {
        self.init(identifier: identifier, packageType: packageType, presentedOfferingContext: presentedOfferingContext, storeProduct: storeProduct)
    }
}

extension Offering {
    init(identifier: String, serverDescription: String, availablePackages: [Package], webCheckoutUrl: URL?) {
        self.init(identifier: identifier, availablePackages: availablePackages,
                  lifetime: availablePackages.first { $0.packageType == .lifetime })
    }
}

extension Offerings {
    static func preview(offerings: [Offering], currentOfferingID: String) -> Offerings {
        let all = Dictionary(uniqueKeysWithValues: offerings.map { ($0.identifier, $0) })
        return Offerings(all: all, current: all[currentOfferingID])
    }
}
