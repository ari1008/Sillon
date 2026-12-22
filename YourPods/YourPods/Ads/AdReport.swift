import CryptoKit
import Foundation

/// Un passage publicitaire, en secondes depuis le début du fichier.
struct AdSpan: Codable, Equatable, Hashable, Sendable {
    var start, end: TimeInterval
    var name: String?
}

/// Les pubs d'un fichier précis. Elles changent à chaque téléchargement : ce rapport ne vaut que pour ces octets-là.
struct AdReport: Codable, Equatable, Sendable {
    enum Origin: String, Codable, Sendable { case mac, device }
    let digest: String
    let origin: Origin
    var spans: [AdSpan]

    static func digest(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 1 << 20), !data.isEmpty { hash.update(data: data) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
