import Foundation

/// Errors surfaced when an App Check token can't be produced.
enum AppCheckTokenError: Error, Equatable {
    case unavailable
}

/// Supplies an App Check token for the share endpoint. A protocol so tests can inject a fake.
protocol AppCheckTokenProviding: Sendable {
    func token(forcingRefresh: Bool) async throws -> String
}

/// Sillon n'embarque pas Firebase : pas de jeton, donc `ShareLinkBuilder` partage le lien d'origine de l'épisode.
struct FirebaseAppCheckTokenProvider: AppCheckTokenProviding {
    func token(forcingRefresh: Bool) async throws -> String { throw AppCheckTokenError.unavailable }
}
