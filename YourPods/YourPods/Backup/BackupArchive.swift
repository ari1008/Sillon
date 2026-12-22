import Foundation
import SQLite3

/// La sauvegarde complète de l'app dans un seul fichier : bibliothèque, positions, favoris, playlists, file, notes,
/// statistiques et réglages.
///
/// Elle ne contient ni les sons (téléchargements et fichiers importés), ni les mots de passe, qui restent dans le trousseau.
struct BackupArchive: Codable, Equatable, Sendable {
    static let fileExtension = "sillon"
    static let currentFormat = 1

    var format = currentFormat
    var date: Date
    var appVersion: String
    /// Les fichiers de chaque dossier de données, par chemin relatif.
    var files: [Place: [String: Data]]
    /// Les réglages de chaque domaine, en liste de propriétés.
    var defaults: [Place: Data]

    enum Place: String, Codable, CaseIterable, Sendable { case app, group }

    enum Failure: LocalizedError, Equatable {
        case notABackup, tooRecent, store

        var errorDescription: String? {
            switch self {
            case .notABackup:
                String(localized: "backup.error.notABackup", defaultValue: "This file isn’t a Sillon backup.",
                       comment: "Error after choosing a file to restore that is not a backup.")
            case .tooRecent:
                String(localized: "backup.error.tooRecent", defaultValue: "This backup comes from a newer version of Sillon. Update the app first.",
                       comment: "Error after choosing a backup made by a later version of the app.")
            case .store:
                String(localized: "backup.error.store", defaultValue: "The library couldn’t be copied. Try again.",
                       comment: "Error when a backup could not be made because the library file could not be read.")
            }
        }
    }

    func encoded() throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try (encoder.encode(self) as NSData).compressed(using: .lzfse) as Data
    }

    static func decoded(_ data: Data) throws -> BackupArchive {
        struct Header: Decodable { let format: Int }
        guard let raw = try? (data as NSData).decompressed(using: .lzfse) as Data,
              let header = try? PropertyListDecoder().decode(Header.self, from: raw) else { throw Failure.notABackup }
        guard header.format <= currentFormat else { throw Failure.tooRecent }
        guard let archive = try? PropertyListDecoder().decode(BackupArchive.self, from: raw),
              archive.files.values.flatMap(\.keys).allSatisfy(isSafe) else { throw Failure.notABackup }
        return archive
    }

    /// Un chemin relatif qui ne sort pas du dossier.
    private static func isSafe(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.split(separator: "/", omittingEmptySubsequences: false).contains { $0.isEmpty || $0 == ".." || $0 == "." }
    }
}

/// Fait une sauvegarde des dossiers de l'app, et remet une sauvegarde en place.
struct BackupService: Sendable {
    struct Location: Sendable {
        let folder: URL
        /// Le domaine de réglages, ou nil quand il n'y en a pas.
        let defaultsDomain: String?
    }

    let locations: [BackupArchive.Place: Location]
    /// Hors des dossiers sauvegardés : la sauvegarde qui attend le prochain démarrage, et l'état d'avant.
    let waitingFolder: URL
    static let storeName = "default.store"

    private var pending: URL { waitingFolder.appendingPathComponent("a-restaurer") }
    var previous: URL { waitingFolder.appendingPathComponent("avant-restauration.\(BackupArchive.fileExtension)") }

    static let live: BackupService = {
        var locations: [BackupArchive.Place: Location] = [
            .app: Location(folder: .applicationSupportDirectory, defaultsDomain: Bundle.main.bundleIdentifier)
        ]
        let group = "group.com.ari1008.sillon"
        if let folder = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) {
            locations[.group] = Location(folder: folder.appendingPathComponent("Library/Application Support", isDirectory: true), defaultsDomain: group)
        }
        return BackupService(locations: locations, waitingFolder: URL.libraryDirectory.appendingPathComponent("Restauration", isDirectory: true))
    }()

    // MARK: - Sauvegarder

    func make(date: Date = .now) throws -> BackupArchive {
        var files: [BackupArchive.Place: [String: Data]] = [:]
        var defaults: [BackupArchive.Place: Data] = [:]
        for (place, location) in locations {
            files[place] = try Self.files(in: location.folder)
            if let domain = location.defaultsDomain {
                let values = (UserDefaults.standard.persistentDomain(forName: domain) ?? [:]).filter { Self.keeps(key: $0.key) }
                defaults[place] = try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
            }
        }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        return BackupArchive(date: date, appVersion: version, files: files, defaults: defaults)
    }

    private static func files(in folder: URL) throws -> [String: Data] {
        var result: [String: Data] = [:]
        let base = folder.resolvingSymlinksInPath().path + "/"
        let found = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
        while let url = found?.nextObject() as? URL {
            let path = String(url.resolvingSymlinksInPath().path.dropFirst(base.count))
            if skips(path) { found?.skipDescendants(); continue }
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            if path.hasSuffix(".store") {
                result[path] = try snapshot(of: url)
            } else {
                result[path] = try Data(contentsOf: url)
            }
        }
        return result
    }

    /// Les sons importés sont trop gros pour une sauvegarde ; les journaux de SQLite sont compris dans la copie de la base.
    private static func skips(_ path: String) -> Bool {
        path == "Livres" || path.hasSuffix("-wal") || path.hasSuffix("-shm") || path.hasSuffix(".bak")
    }

    /// Ni les réglages du système, ni ce qui ressemble à un secret, ni ce que l'app a retenu des serveurs.
    static func keeps(key: String) -> Bool {
        let lower = key.lowercased()
        return !["apple", "ns", "com.apple", "ak", "pk", "web", "metal"].contains(where: lower.hasPrefix)
            && !["token", "secret", "password", "apikey", "validators"].contains(where: lower.contains)
    }

    /// Une copie cohérente de la base pendant que l'app s'en sert.
    private static func snapshot(of store: URL) throws -> Data {
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).store")
        defer { try? FileManager.default.removeItem(at: copy) }
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        guard sqlite3_open_v2(store.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { throw BackupArchive.Failure.store }
        sqlite3_busy_timeout(database, 5_000)
        let quoted = copy.path.replacingOccurrences(of: "'", with: "''")
        guard sqlite3_exec(database, "VACUUM INTO '\(quoted)'", nil, nil, nil) == SQLITE_OK else { throw BackupArchive.Failure.store }
        return try Data(contentsOf: copy)
    }

    // MARK: - Restaurer

    /// Garde la sauvegarde pour le prochain démarrage. La base est ouverte tant que l'app tourne : la remplacer sous elle
    /// l'abîmerait.
    func scheduleRestore(of data: Data) throws -> BackupArchive {
        let archive = try BackupArchive.decoded(data)
        try FileManager.default.createDirectory(at: waitingFolder, withIntermediateDirectories: true)
        try data.write(to: pending, options: .atomic)
        return archive
    }

    var isRestoreWaiting: Bool { FileManager.default.fileExists(atPath: pending.path) }
    func cancelRestore() { try? FileManager.default.removeItem(at: pending) }

    /// À appeler avant d'ouvrir la base. Met d'abord l'état présent de côté, puis le remplace. Si une écriture échoue,
    /// l'état présent est remis.
    @discardableResult
    func applyWaitingRestore() -> Bool {
        guard let data = try? Data(contentsOf: pending) else { return false }
        // Une seule tentative : une sauvegarde qui fait échouer le démarrage ne doit pas revenir à chaque fois.
        cancelRestore()
        guard let archive = try? BackupArchive.decoded(data), let current = try? make() else { return false }
        do {
            try current.encoded().write(to: previous, options: .atomic)
            try replace(with: archive)
            return true
        } catch {
            try? replace(with: current)
            return false
        }
    }

    private func replace(with archive: BackupArchive) throws {
        let manager = FileManager.default
        for (place, location) in locations {
            guard let saved = archive.files[place] else { continue }
            for path in try Self.files(in: location.folder).keys where saved[path] == nil {
                try manager.removeItem(at: location.folder.appendingPathComponent(path))
            }
            for (path, data) in saved {
                let target = location.folder.appendingPathComponent(path)
                try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                if path.hasSuffix(".store") {
                    for journal in ["-wal", "-shm"] { try? manager.removeItem(atPath: target.path + journal) }
                }
                try data.write(to: target, options: .atomic)
            }
            if let domain = location.defaultsDomain, let data = archive.defaults[place],
               let values = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
                // Ce qui n'est jamais sauvegardé (secrets, réglages du système) garde sa valeur présente.
                let kept = (UserDefaults.standard.persistentDomain(forName: domain) ?? [:]).filter { !Self.keeps(key: $0.key) }
                UserDefaults.standard.setPersistentDomain(kept.merging(values.filter { Self.keeps(key: $0.key) }) { _, new in new }, forName: domain)
            }
        }
    }
}
