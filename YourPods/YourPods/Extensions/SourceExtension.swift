import CryptoKit
import Foundation

/// Une extension : un petit script qui apprend à l'app à lire un site. Elle vient d'une liste publique, s'installe d'un geste
/// et se met à jour sans nouvelle version de l'app.
struct SourceExtension: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let name: String
    let version: Int
    var language: String?
    var summary: String?
    /// Les seuls sites que le script peut joindre, sous-domaines compris.
    let domains: [String]
    /// L'adresse du script, relative à celle de la liste.
    let script: String
    let sha256: String

    var isValid: Bool {
        id.range(of: "^[a-z0-9-]{1,40}$", options: .regularExpression) != nil && !name.isEmpty
            && !domains.isEmpty && domains.allSatisfy(Self.isPublicDomain)
    }

    /// Un nom de domaine public : ni une adresse IP, ni un appareil du réseau de la maison.
    private static func isPublicDomain(_ domain: String) -> Bool {
        domain.range(of: "^([a-z0-9-]+\\.)+[a-z]{2,}$", options: .regularExpression) != nil
            && ![".local", ".localhost", ".internal", ".home", ".lan", ".arpa", ".invalid"].contains(where: domain.hasSuffix)
    }

    /// Vrai si le script a le droit de joindre cette adresse, ou de la donner à lire à l'app.
    func allows(_ url: URL) -> Bool { Self.allows(url, domains: domains) }

    static func allows(_ url: URL, domains: [String]) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil, url.port == nil || url.port == 443,
              let host = url.host?.lowercased() else { return false }
        return domains.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    func allowed(_ address: String?) -> String? {
        address.flatMap { URL(string: $0) }.flatMap { allows($0) ? $0.absoluteString : nil }
    }
}

/// Une liste d'extensions, telle qu'elle est publiée.
struct ExtensionList: Codable, Equatable, Sendable {
    static let currentFormat = 1
    static let official = URL(string: "https://raw.githubusercontent.com/ari1008/Sillon/extensions/index.json")!

    let format: Int
    let name: String
    let extensions: [SourceExtension]

    static func decoded(_ data: Data) throws -> ExtensionList {
        struct Header: Decodable { let format: Int }
        guard let header = try? JSONDecoder().decode(Header.self, from: data) else { throw ExtensionError.notAList }
        guard header.format <= currentFormat else { throw ExtensionError.tooRecent }
        guard let list = try? JSONDecoder().decode(ExtensionList.self, from: data) else { throw ExtensionError.notAList }
        return ExtensionList(format: list.format, name: list.name, extensions: list.extensions.filter(\.isValid))
    }
}

struct InstalledExtension: Codable, Equatable, Identifiable, Sendable {
    var info: SourceExtension
    /// La liste d'où elle vient : elle seule peut la mettre à jour.
    let list: URL
    var isEnabled = true
    var id: String { info.id }
}

enum ExtensionError: LocalizedError, Equatable {
    case notAList, tooRecent, damaged, timeout
    case notInstalled(String)
    case forbidden(String)
    case script(String)

    var errorDescription: String? {
        switch self {
        case .notAList:
            String(localized: "extensions.error.notAList", defaultValue: "This address doesn’t lead to a list of extensions.",
                   comment: "Error after adding the address of a list of extensions.")
        case .tooRecent:
            String(localized: "extensions.error.tooRecent", defaultValue: "This list needs a newer version of Sillon.",
                   comment: "Error when a list of extensions uses a format this version of the app does not know.")
        case .damaged:
            String(localized: "extensions.error.damaged", defaultValue: "The extension didn’t arrive complete. Try again in a few minutes.",
                   comment: "Error when a downloaded extension does not match what its list announced.")
        case .timeout:
            String(localized: "extensions.error.timeout", defaultValue: "The site took too long to answer.",
                   comment: "Error when an extension did not finish in time.")
        case .notInstalled(let id):
            String(localized: "extensions.error.notInstalled", defaultValue: "Install the “\(id)” extension on this device, from Sources.",
                   comment: "Error when a book or feed needs an extension that is not installed here. The placeholder is the extension's identifier.")
        case .forbidden(let host):
            String(localized: "extensions.error.forbidden", defaultValue: "The extension tried to reach \(host), which it didn’t declare.",
                   comment: "Error when an extension tries to contact a site it did not announce. The placeholder is a domain name.")
        case .script(let message):
            message
        }
    }
}

/// Les extensions installées, sur le disque. Le dossier fait partie des sauvegardes.
struct ExtensionLibrary: Sendable {
    struct State: Codable, Equatable, Sendable {
        var installed: [InstalledExtension] = []
        var lists: [URL] = [ExtensionList.official]
        var lastCheck: Date?
    }

    let folder: URL
    static let shared = ExtensionLibrary(folder: .applicationSupportDirectory.appendingPathComponent("Extensions", isDirectory: true))

    private var stateFile: URL { folder.appendingPathComponent("extensions.json") }
    private func scriptFile(_ id: String) -> URL { folder.appendingPathComponent("\(id).js") }

    var state: State {
        (try? Data(contentsOf: stateFile)).flatMap { try? JSONDecoder().decode(State.self, from: $0) } ?? State()
    }

    func save(_ state: State) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(state).write(to: stateFile, options: .atomic)
    }

    func saveScript(_ script: Data, for info: SourceExtension) throws {
        guard info.isValid, String(data: script, encoding: .utf8) != nil,
              SHA256.hash(data: script).map({ String(format: "%02x", $0) }).joined() == info.sha256.lowercased() else { throw ExtensionError.damaged }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try script.write(to: scriptFile(info.id), options: .atomic)
    }

    func removeScript(of id: String) { try? FileManager.default.removeItem(at: scriptFile(id)) }

    func runner(for id: String, session: URLSession = ExtensionRunner.session) throws -> ExtensionRunner {
        guard let found = state.installed.first(where: { $0.id == id }),
              let script = try? String(contentsOf: scriptFile(id), encoding: .utf8) else { throw ExtensionError.notInstalled(id) }
        return ExtensionRunner(info: found.info, script: script, session: session)
    }
}
