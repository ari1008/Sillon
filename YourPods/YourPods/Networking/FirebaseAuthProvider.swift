import Foundation

/// Sillon n'a pas de compte en ligne et n'embarque pas le SDK Firebase.
///
/// Le nom vient du code d'origine, qui le cite à une dizaine d'endroits : le garder évite de toucher à ces fichiers.
/// Personne n'est jamais connecté, et chaque demande de connexion échoue sans rien envoyer.
final class FirebaseAuthProvider: AuthProvider, Sendable {
    var isAuthenticated: Bool { false }
    var currentUserID: String? { nil }
    var currentUserEmail: String? { nil }

    func signIn(email: String, password: String) async throws -> String { throw Self.unavailable }
    func createUser(email: String, password: String) async throws -> String { throw Self.unavailable }
    func getValidToken() async throws -> String { throw AuthProviderError.notAuthenticated }
    func getValidToken(forcingRefresh: Bool) async throws -> String { throw AuthProviderError.notAuthenticated }
    func signOut() async {}

    /// Prévient une seule fois que personne n'est connecté ; le jeton rendu ne sert à rien.
    static func observeAuthState(_ onChange: @escaping @Sendable (String?) -> Void) -> any NSObjectProtocol {
        onChange(nil)
        return NSObject()
    }

    private static var unavailable: AuthProviderError { .unknown(message: NetworkErrorCopy.authUnavailableInBuild) }
}
