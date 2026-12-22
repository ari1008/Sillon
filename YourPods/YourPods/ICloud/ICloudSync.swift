import CloudKit
import CryptoKit
import Foundation
import os

/// La synchro iCloud : abonnements et positions d'écoute, dans la base privée de la personne.
///
/// L'app sait déjà synchroniser avec un serveur gPodder. Ici, iCloud joue ce rôle : `ICloudSyncProtocol` répond aux mêmes
/// requêtes, sans réseau vers un serveur, et tout le reste (fusion, conflits, envois en attente) sert tel quel.
enum ICloudSync {
    static let host = "icloud.sillon.invalid"
    static let address = "https://\(host)"
    static let container = "iCloud.com.ari1008.sillon"

    static func isAddress(_ url: String?) -> Bool { url.flatMap(URL.init(string:))?.host() == host }

    /// Vrai si cette app est signée avec notre conteneur. Sans ce droit (IPA non signé), créer le conteneur ferme l'app.
    static let isAvailable: Bool = {
        guard let profile = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: profile) else { return false }
        return data.range(of: Data(container.utf8)) != nil
    }()

    static let choiceTitle = LocalizedStringResource("icloud.choice.title", defaultValue: "iCloud",
        comment: "Choice button: sync through the listener's own iCloud. A product name; never translated.")
    static let choiceLine = LocalizedStringResource("icloud.choice.line", defaultValue: "Your iPhone and iPad, with your Apple account. Nothing to set up.",
        comment: "Line under the iCloud choice.")

    /// Un nom par appareil, pour savoir d'où vient une écoute.
    static func newDeviceID() -> String { "sillon-" + UUID().uuidString.prefix(8).lowercased() }

    /// Ce que l'app enregistre comme « serveur » : aucun compte ni mot de passe à saisir.
    static func form(deviceID: String) -> ServerForm {
        ServerForm(kind: .gpodder, profileName: "iCloud", serverURL: address, username: "iCloud", password: "iCloud",
                   deviceID: deviceID, authMethod: .manual)
    }

    enum Failure: LocalizedError, Equatable {
        case unavailable, noAccount, full

        var errorDescription: String? {
            switch self {
            case .unavailable:
                String(localized: "icloud.error.unavailable", defaultValue: "This copy of Sillon is not signed for iCloud. Install it from Xcode to sync.",
                       comment: "Error when the installed app has no right to use iCloud.")
            case .noAccount:
                String(localized: "icloud.error.noAccount", defaultValue: "Sign in to iCloud in the Settings app, and allow Sillon to use it.",
                       comment: "Error when no iCloud account is usable on the device.")
            case .full:
                String(localized: "icloud.error.full", defaultValue: "Your iCloud storage is full.",
                       comment: "Error when iCloud has no room left.")
            }
        }
    }
}

/// Une ligne partagée entre les appareils : un abonnement, ou la dernière écoute d'un épisode.
struct ICloudItem: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case subscription = "Abonnement", listening = "Ecoute" }

    let kind: Kind
    /// Le nom de la fiche dans iCloud : le même pour le même contenu, d'où qu'il vienne.
    let name: String
    /// L'adresse du flux, ou l'action d'écoute en JSON.
    var value: String
    /// Faux pour un abonnement retiré.
    var isPresent: Bool
    /// Quand c'est arrivé, sur l'appareil où c'est arrivé. Entre deux versions, la plus récente gagne.
    var date: Int

    static func subscription(_ url: String, isPresent: Bool, date: Int) -> ICloudItem {
        ICloudItem(kind: .subscription, name: "a-" + digest(url), value: url, isPresent: isPresent, date: date)
    }

    static func listening(_ action: [String: Any]) -> ICloudItem? {
        guard let parsed = EpisodeAction.from(json: action), parsed.isPlayStateAction,
              let data = try? JSONSerialization.data(withJSONObject: action, options: .sortedKeys) else { return nil }
        return ICloudItem(kind: .listening, name: "e-" + digest(parsed.podcast + "|" + parsed.episode),
                          value: String(decoding: data, as: UTF8.self), isPresent: true, date: parsed.timestamp)
    }

    private static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// Ce qui a changé dans iCloud depuis un jeton. `isReset` : le jeton ne valait plus rien, tout a été relu.
struct ICloudChanges: Sendable {
    var items: [ICloudItem] = []
    var token: Data?
    var isReset = false
}

protocol ICloudRecords: Sendable {
    func changes(since token: Data?) async throws -> ICloudChanges
    func save(_ items: [ICloudItem]) async throws
}

/// La vraie base, dans une zone à part : iCloud sait dire ce qui y a changé depuis la dernière fois.
struct CloudKitRecords: ICloudRecords {
    private static let zone = CKRecordZone.ID(zoneName: "Sillon")
    private static let batch = 200

    private func database() async throws -> CKDatabase {
        guard ICloudSync.isAvailable else { throw ICloudSync.Failure.unavailable }
        let container = CKContainer(identifier: ICloudSync.container)
        guard try await container.accountStatus() == .available else { throw ICloudSync.Failure.noAccount }
        return container.privateCloudDatabase
    }

    func changes(since token: Data?) async throws -> ICloudChanges {
        let database = try await database()
        do {
            return try await read(from: database, since: token)
        } catch let error as CKError where [.changeTokenExpired, .zoneNotFound, .userDeletedZone].contains(error.code) {
            if error.code != .changeTokenExpired {
                _ = try await database.modifyRecordZones(saving: [CKRecordZone(zoneID: Self.zone)], deleting: [])
            }
            var changes = try await read(from: database, since: nil)
            changes.isReset = true
            return changes
        }
    }

    private func read(from database: CKDatabase, since token: Data?) async throws -> ICloudChanges {
        var cursor = try token.flatMap { try NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: $0) }
        var changes = ICloudChanges()
        while true {
            let page = try await database.recordZoneChanges(inZoneWith: Self.zone, since: cursor)
            changes.items += page.modificationResultsByID.values.compactMap { try? $0.get().record }.compactMap(Self.item)
            cursor = page.changeToken
            guard page.moreComing else { break }
        }
        changes.token = try cursor.map { try NSKeyedArchiver.archivedData(withRootObject: $0, requiringSecureCoding: true) }
        return changes
    }

    func save(_ items: [ICloudItem]) async throws {
        let database = try await database()
        for start in stride(from: 0, to: items.count, by: Self.batch) {
            let records = items[start..<min(start + Self.batch, items.count)].map(Self.record)
            do {
                let (saved, _) = try await database.modifyRecords(saving: records, deleting: [], savePolicy: .changedKeys, atomically: true)
                for result in saved.values { _ = try result.get() }
            } catch let error as CKError where error.code == .quotaExceeded {
                throw ICloudSync.Failure.full
            }
        }
    }

    // Les champs sont chiffrés : seuls les appareils de la personne savent les lire.
    static func record(_ item: ICloudItem) -> CKRecord {
        let record = CKRecord(recordType: item.kind.rawValue, recordID: CKRecord.ID(recordName: item.name, zoneID: zone))
        record.encryptedValues["valeur"] = item.value
        record["present"] = item.isPresent ? 1 : 0
        record["date"] = item.date
        return record
    }

    static func item(_ record: CKRecord) -> ICloudItem? {
        guard let kind = ICloudItem.Kind(rawValue: record.recordType), let value = record.encryptedValues["valeur"] as? String else { return nil }
        return ICloudItem(kind: kind, name: record.recordID.recordName, value: value,
                          isPresent: (record["present"] as? Int ?? 1) != 0, date: record["date"] as? Int ?? 0)
    }
}

/// Répond comme un serveur gPodder à partir de ce qu'il y a dans iCloud.
///
/// Il garde sur l'appareil une copie de ce qu'il a lu, où chaque ligne porte le numéro du moment où elle a changé ici.
/// Ce numéro sert de repère à l'app (« donne-moi ce qui a changé depuis »).
actor ICloudServer {
    static let live = ICloudServer(records: CloudKitRecords(),
                                   file: URL.applicationSupportDirectory.appending(path: "iCloud/copie.json"))

    private struct Mirror: Codable {
        struct Row: Codable { var item: ICloudItem; var revision: Int }
        var token: Data?
        var revision = 0
        var rows: [String: Row] = [:]
    }

    private let records: any ICloudRecords
    private let file: URL
    private let now: @Sendable () -> Date
    private var loaded: Mirror?
    private let logger = Logger(subsystem: "com.yourpods", category: "sync.icloud")

    init(records: any ICloudRecords, file: URL, now: @escaping @Sendable () -> Date = { .now }) {
        self.records = records
        self.file = file
        self.now = now
    }

    // MARK: - Les quatre requêtes

    func answer(path: String, since: Int, body: Data) async throws -> Data? {
        let answer: [String: Any]
        switch path {
        case let path where path.hasSuffix("/gpoddersync/subscriptions"):
            let mirror = try await refreshed()
            let rows = mirror.rows.values.filter { $0.item.kind == .subscription && $0.revision > since }.map(\.item)
            // Au premier appel, un abonnement retiré ailleurs n'a pas à être retiré ici.
            answer = ["add": rows.filter(\.isPresent).map(\.value).sorted(),
                    "remove": since == 0 ? [] : rows.filter { !$0.isPresent }.map(\.value).sorted(),
                    "timestamp": mirror.revision]
        case let path where path.hasSuffix("/gpoddersync/subscription_change/create"):
            let change = try JSONSerialization.jsonObject(with: body) as? [String: [String]] ?? [:]
            let date = Int(now().timeIntervalSince1970)
            try await store((change["add"] ?? []).map { .subscription($0, isPresent: true, date: date) }
                            + (change["remove"] ?? []).map { .subscription($0, isPresent: false, date: date) })
            answer = ["update_urls": [String]()]
        case let path where path.hasSuffix("/gpoddersync/episode_action"):
            let mirror = try await refreshed()
            let actions = mirror.rows.values.filter { $0.item.kind == .listening && $0.revision > since }
                .compactMap { try? JSONSerialization.jsonObject(with: Data($0.item.value.utf8)) }
            answer = ["actions": actions, "timestamp": mirror.revision]
        case let path where path.hasSuffix("/gpoddersync/episode_action/create"):
            let actions = try JSONSerialization.jsonObject(with: body) as? [[String: Any]] ?? []
            try await store(actions.compactMap(ICloudItem.listening))
            answer = ["update_urls": [String]()]
        default:
            return nil
        }
        return try JSONSerialization.data(withJSONObject: answer)
    }

    // MARK: - La copie

    private func refreshed() async throws -> Mirror {
        let start = mirror()
        let changes = try await records.changes(since: start.token)
        // Relue après l'attente : une autre requête a pu la changer.
        var mirror = mirror()
        if changes.isReset { mirror.rows = [:] }
        merge(changes.items, into: &mirror)
        mirror.token = changes.token
        try write(mirror)
        return mirror
    }

    /// Envoie ce qui est plus récent que ce qu'iCloud a déjà. Rien n'est noté ici tant qu'iCloud n'a pas accepté.
    private func store(_ items: [ICloudItem]) async throws {
        guard !items.isEmpty else { return }
        let known = try await refreshed().rows
        var latest: [String: ICloudItem] = [:]
        for item in items where item.date >= (latest[item.name]?.date ?? 0) { latest[item.name] = item }
        let news = latest.values.filter { item in
            guard let old = known[item.name]?.item else { return true }
            return item.date >= old.date && (item.value != old.value || item.isPresent != old.isPresent)
        }
        guard !news.isEmpty else { return }
        try await records.save(news.sorted { $0.name < $1.name })
        var mirror = mirror()
        merge(news, into: &mirror)
        try write(mirror)
        logger.info("⟦icloud⟧ \(news.count) ligne(s) envoyée(s)")
    }

    private func merge(_ items: [ICloudItem], into mirror: inout Mirror) {
        let changed = items.filter { mirror.rows[$0.name]?.item != $0 }
        guard !changed.isEmpty else { return }
        // L'heure plutôt qu'un simple compteur : si la copie est effacée, le numéro ne repart pas en arrière.
        mirror.revision = max(mirror.revision + 1, Int(now().timeIntervalSince1970))
        for item in changed { mirror.rows[item.name] = Mirror.Row(item: item, revision: mirror.revision) }
    }

    private func mirror() -> Mirror {
        if let loaded { return loaded }
        let read = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Mirror.self, from: $0) } ?? Mirror()
        loaded = read
        return read
    }

    private func write(_ mirror: Mirror) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(mirror).write(to: file, options: .atomic)
        loaded = mirror
    }
}

/// Fait passer par `ICloudServer` les requêtes adressées à iCloud. Elles ne quittent jamais l'app sous cette forme.
// Concurrency-safety: aucun état ; URLSession se charge d'appeler son client sur le bon fil.
final class ICloudSyncProtocol: URLProtocol, @unchecked Sendable {
    // Concurrency-safety: remplacé seulement par les tests, avant toute requête.
    nonisolated(unsafe) static var server = ICloudServer.live
    private var work: Task<Void, Never>?

    static func register() { URLProtocol.registerClass(ICloudSyncProtocol.self) }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == ICloudSync.host }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let since = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "since" }?.value.flatMap(Int.init) ?? 0
        let body = request.httpBody ?? request.httpBodyStream.map(Self.read) ?? Data()
        let server = Self.server
        // Concurrency-safety: URLSession attend la réponse ou `stopLoading` ; personne d'autre ne touche à cet objet entre-temps.
        nonisolated(unsafe) let loader = self
        work = Task {
            do {
                let answer = try await server.answer(path: url.path(), since: since, body: body)
                guard !Task.isCancelled, let response = HTTPURLResponse(url: url, statusCode: answer == nil ? 404 : 200, httpVersion: nil,
                                                                        headerFields: ["Content-Type": "application/json"]) else { return }
                loader.client?.urlProtocol(loader, didReceive: response, cacheStoragePolicy: .notAllowed)
                loader.client?.urlProtocol(loader, didLoad: answer ?? Data())
                loader.client?.urlProtocolDidFinishLoading(loader)
            } catch {
                // URLSession ne garde d'une erreur Swift que son numéro : le texte voyage à part.
                let readable = NSError(domain: "Sillon.iCloud", code: 1, userInfo: [NSLocalizedDescriptionKey: error.localizedDescription])
                if !Task.isCancelled { loader.client?.urlProtocol(loader, didFailWithError: readable) }
            }
        }
    }

    override func stopLoading() { work?.cancel() }

    private static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 16_384)
        while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { data.append(contentsOf: buffer[..<count]) }
        return data
    }
}

extension ServerProfile {
    var isICloud: Bool { ICloudSync.isAddress(baseUrl) }
    /// Un vrai serveur Nextcloud ou gPodder, avec un compte : c'est là que les notes peuvent partir.
    var isNextcloudLike: Bool { profileType == .gpodder && !isLocal && !isICloud }
}
