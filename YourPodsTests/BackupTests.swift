import SQLite3
import XCTest
@testable import YourPods

/// La sauvegarde complète : ce qu'elle prend, ce qu'elle laisse, et la remise en place au démarrage.
final class BackupTests: XCTestCase {
    private var root: URL!
    private var data: URL { root.appendingPathComponent("Données", isDirectory: true) }
    private let domain = "sillon.tests.sauvegarde"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: data.appendingPathComponent("listes"), withIntermediateDirectories: true)
        UserDefaults.standard.setPersistentDomain([:], forName: domain)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        UserDefaults.standard.removePersistentDomain(forName: domain)
    }

    private var service: BackupService {
        BackupService(locations: [.app: .init(folder: data, defaultsDomain: domain)], waitingFolder: root.appendingPathComponent("Attente"))
    }

    private func write(_ text: String, _ path: String) throws {
        try Data(text.utf8).write(to: data.appendingPathComponent(path))
    }

    private func read(_ path: String) -> String? { try? String(contentsOf: data.appendingPathComponent(path), encoding: .utf8) }

    private func sql(_ statements: String, keepOpen: Bool = false) throws -> OpaquePointer? {
        var database: OpaquePointer?
        XCTAssertEqual(sqlite3_open(data.appendingPathComponent("default.store").path, &database), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(database, statements, nil, nil, nil), SQLITE_OK)
        if keepOpen { return database }
        sqlite3_close(database)
        return nil
    }

    private func titles() -> [String] {
        var database: OpaquePointer?, statement: OpaquePointer?, result: [String] = []
        sqlite3_open(data.appendingPathComponent("default.store").path, &database)
        sqlite3_prepare_v2(database, "SELECT titre FROM livre ORDER BY titre", -1, &statement, nil)
        while sqlite3_step(statement) == SQLITE_ROW { result.append(String(cString: sqlite3_column_text(statement, 0))) }
        sqlite3_finalize(statement); sqlite3_close(database)
        return result
    }

    func test_backupThenRestore_bringsEverythingBack() throws {
        // La base reste ouverte, son journal non vidé, comme dans l'app.
        let open = try sql("PRAGMA journal_mode=WAL; CREATE TABLE livre(titre TEXT); INSERT INTO livre VALUES('Candide');", keepOpen: true)
        try write("ancien", "listes/a.json")
        UserDefaults.standard.setPersistentDomain(["vitesse": 1.5, "authToken": "x"], forName: domain)
        let saved = try service.make().encoded()
        sqlite3_close(open)

        _ = try sql("DELETE FROM livre; INSERT INTO livre VALUES('Autre');")
        try write("nouveau", "listes/a.json")
        try write("à effacer", "listes/b.json")
        UserDefaults.standard.setPersistentDomain(["vitesse": 2.0, "ajouté": 1, "authToken": "présent"], forName: domain)

        let archive = try service.scheduleRestore(of: saved)
        XCTAssertEqual(archive.format, BackupArchive.currentFormat)
        XCTAssertEqual(read("listes/a.json"), "nouveau", "rien ne change avant le redémarrage")
        XCTAssertTrue(service.applyWaitingRestore())

        XCTAssertEqual(titles(), ["Candide"])
        XCTAssertEqual(read("listes/a.json"), "ancien")
        XCTAssertNil(read("listes/b.json"))
        let settings = UserDefaults.standard.persistentDomain(forName: domain)
        XCTAssertEqual(settings?["vitesse"] as? Double, 1.5)
        XCTAssertNil(settings?["ajouté"])
        XCTAssertEqual(settings?["authToken"] as? String, "présent", "un secret n'est ni sauvegardé ni effacé")
        XCTAssertFalse(service.isRestoreWaiting)
        XCTAssertFalse(service.applyWaitingRestore(), "une seule fois")

        // L'état d'avant est gardé, et se remet de la même façon.
        _ = try service.scheduleRestore(of: Data(contentsOf: service.previous))
        XCTAssertTrue(service.applyWaitingRestore())
        XCTAssertEqual(titles(), ["Autre"])
        XCTAssertEqual(read("listes/b.json"), "à effacer")
    }

    func test_importedSound_isLeftOut_andLeftInPlace() throws {
        try FileManager.default.createDirectory(at: data.appendingPathComponent("Livres/x"), withIntermediateDirectories: true)
        try write("son", "Livres/x/1.mp3")
        let archive = try service.make()
        XCTAssertEqual(archive.files[.app]?.keys.filter { $0.hasPrefix("Livres") }, [])
        _ = try service.scheduleRestore(of: archive.encoded())
        XCTAssertTrue(service.applyWaitingRestore())
        XCTAssertEqual(read("Livres/x/1.mp3"), "son")
    }

    func test_whatIsNotABackup_isRefused() throws {
        XCTAssertThrowsError(try service.scheduleRestore(of: Data("bonjour".utf8))) { XCTAssertEqual($0 as? BackupArchive.Failure, .notABackup) }
        var newer = BackupArchive(date: .now, appVersion: "9", files: [:], defaults: [:])
        newer.format = 99
        XCTAssertThrowsError(try service.scheduleRestore(of: newer.encoded())) { XCTAssertEqual($0 as? BackupArchive.Failure, .tooRecent) }
        for path in ["../dehors", "/etc/x", "a/../../b", "a//b", ""] {
            let bad = BackupArchive(date: .now, appVersion: "1", files: [.app: [path: Data()]], defaults: [:])
            XCTAssertThrowsError(try service.scheduleRestore(of: bad.encoded()), path) { XCTAssertEqual($0 as? BackupArchive.Failure, .notABackup) }
        }
        XCTAssertFalse(service.isRestoreWaiting)
    }
}
