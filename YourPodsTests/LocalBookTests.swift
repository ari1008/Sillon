import AVFoundation
import XCTest
@testable import YourPods

/// Les livres faits avec les fichiers de l'utilisateur : copie, ordre, adresses et refus.
final class LocalBookTests: XCTestCase {
    private var folder: URL!
    private var store: LocalBookStore!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        store = LocalBookStore(root: folder.appendingPathComponent("Livres", isDirectory: true))
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    /// Un vrai fichier AAC d'une seconde de silence.
    @discardableResult
    private func sound(_ path: String, seconds: Double = 1) throws -> URL {
        let url = folder.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let made = folder.appendingPathComponent("\(UUID().uuidString).m4a")
        do {
            let file = try AVAudioFile(forWriting: made, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1])
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(44_100 * seconds)))
            buffer.frameLength = buffer.frameCapacity
            try file.write(from: buffer)
        }
        try FileManager.default.moveItem(at: made, to: url)
        return url
    }

    func test_filesChosenTogether_becomeOneBook_inNaturalOrder() async throws {
        let files = [try sound("Mon livre/10 fin.m4a"), try sound("Mon livre/2 suite.m4a"), try sound("Mon livre/1 début.m4a")]
        let books = try await store.add(files)
        let book = try XCTUnwrap(books.first)
        XCTAssertEqual(books.count, 1)
        XCTAssertEqual(book.title, "Mon livre")
        XCTAssertEqual(book.chapters.map(\.title), ["1 début", "2 suite", "10 fin"])
        XCTAssertEqual(book.chapters.compactMap(\.seconds).count, 3)
        XCTAssertEqual(store.book(id: book.id), book, "la fiche se relit")
        for chapter in book.chapters { XCTAssertNotNil(store.file(forGuid: book.guid(of: chapter))) }
    }

    func test_aFolder_isReadWithItsSubfolders_andSameNamesDoNotCollide() async throws {
        try sound("Tome/CD1/01.m4a"); try sound("Tome/CD2/01.m4a")
        try Data("x".utf8).write(to: folder.appendingPathComponent("Tome/notes.txt"))
        let books = try await store.add([folder.appendingPathComponent("Tome")])
        XCTAssertEqual(books.map(\.chapters.count), [2])
        XCTAssertEqual(Set(books[0].chapters.map(\.file)).count, 2)
    }

    func test_eachM4B_isItsOwnBook() async throws {
        let books = try await store.add([try sound("Un.m4b"), try sound("Deux.m4b")])
        XCTAssertEqual(Set(books.map(\.title)), ["Un", "Deux"])
        XCTAssertEqual(store.books().count, 2)
    }

    func test_whatIsNotSound_isRefused_andLeavesNothing() async throws {
        let text = folder.appendingPathComponent("faux.mp3")
        try Data("pas un son".utf8).write(to: text)
        do { _ = try await store.add([try sound("Bon.m4b"), text]); XCTFail("accepté") }
        catch { XCTAssertEqual(error as? LocalBookStore.ImportError, .unreadable("faux.mp3")) }
        XCTAssertTrue(store.books().isEmpty, "le livre valide choisi avec est retiré aussi")
        do { _ = try await store.add([folder.appendingPathComponent("image.jpg")]); XCTFail("accepté") }
        catch { XCTAssertEqual(error as? LocalBookStore.ImportError, .noAudio) }
    }

    func test_addresses_neverLeaveTheBooksFolder() throws {
        let id = UUID().uuidString
        XCTAssertEqual(LocalBook.id(fromFeedURL: LocalBook.feedURL(for: id)), id)
        XCTAssertNil(LocalBook.id(fromFeedURL: "https://exemple.org/\(id)"))
        XCTAssertNil(LocalBook.id(fromFeedURL: "https://\(LocalBook.host)/../x"))
        try Data().write(to: folder.appendingPathComponent("secret"))
        for guid in ["fichier:../secret", "fichier:\(id)/../../secret", "fichier:\(id)/..", "secret", "fichier:"] {
            XCTAssertNil(store.file(forGuid: guid), guid)
        }
        XCTAssertNil(store.file(forAddress: try XCTUnwrap(URL(string: "https://\(LocalBook.host)/\(id)/..%2F..%2Fsecret"))))
    }

    func test_search_ignoresAccentsAndCase() async throws {
        _ = try await store.add([try sound("L'Été.m4b"), try sound("Hiver.m4b")])
        XCTAssertEqual(store.books(matching: "ete").map(\.title), ["L'Été"])
        XCTAssertEqual(store.books(matching: "été hiver").count, 0)
    }

    func test_asFeed_isABookInReadingOrder() {
        let book = LocalBook(id: UUID().uuidString, title: "T", author: "A", hasCover: true, addedAt: .now,
                             chapters: [.init(file: "1.mp3", title: "Un", seconds: 5), .init(file: "2.mp3", title: "Deux", seconds: nil)])
        let feed = book.asFeed()
        XCTAssertTrue(BookFeed.isBook(book.feedURL))
        XCTAssertEqual(feed.podcast.logoUrl, "\(book.feedURL)/couverture")
        XCTAssertEqual(feed.episodes.map(\.guid), ["fichier:\(book.id)/1.mp3", "fichier:\(book.id)/2.mp3"])
        XCTAssertEqual(feed.episodes.map(\.durationSeconds), [5, nil])
        XCTAssertLessThan(feed.episodes[0].pubDate!, feed.episodes[1].pubDate!)
    }

    func test_remove_deletesOnlyThatBook() async throws {
        let books = try await store.add([try sound("Un.m4b"), try sound("Deux.m4b")])
        store.remove(id: books[0].id)
        store.remove(id: "..")
        XCTAssertEqual(store.books().map(\.id), [books[1].id])
    }

    // MARK: - Formats et chapitres

    private func fixture(_ name: String) -> URL {
        URL(filePath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/livres/\(name)")
    }

    func test_everyFormatTheDeviceReads_isAccepted() async throws {
        for name in ["son.mp3", "son.wav", "son.aiff", "son.flac", "son.ac3", "son.opus", "sans-chapitres.mp4"] {
            do {
                let books = try await store.add([fixture(name)])
                XCTAssertEqual(books.first?.chapters.count, 1, name)
                XCTAssertGreaterThan(books.first?.chapters.first?.seconds ?? 0, 0, name)
            } catch { XCTFail("\(name) : \(error)") }
        }
    }

    func test_aVideoWithoutSound_isRefused() async throws {
        do { _ = try await store.add([fixture("muet.mp4")]); XCTFail("accepté") }
        catch { XCTAssertEqual(error as? LocalBookStore.ImportError, .unreadable("muet.mp4")) }
    }

    func test_filesWithTheirOwnChapters_areWholeBooks_andKeepThem() async throws {
        let books = try await store.add([fixture("chapitres.mp4"), fixture("chapitres.m4b"), fixture("son.mp3"), fixture("sans-chapitres.mp4")])
        XCTAssertEqual(books.map(\.chapters.count).sorted(), [1, 1, 2], "deux livres entiers, et un livre avec les deux autres fichiers")
        for book in books where book.title == "Le Horla" {
            XCTAssertEqual(book.author, "Guy de Maupassant")
            let feed = book.asFeed().episodes[0]
            let episode = Episode(guid: feed.guid ?? "", title: "")
            episode.audioUrl = feed.audioUrl
            var item = try XCTUnwrap(QueueItem.from(episode: episode))
            item.localFileUrl = store.file(forGuid: item.id)
            let chapters = await EmbeddedChapterExtractor().chapters(for: item)
            XCTAssertEqual(chapters.map { $0.title }, ["8 mai", "12 mai", "Fin"], book.chapters[0].file)
            XCTAssertEqual(chapters.map { Int($0.startTime.rounded()) }, [0, 3, 6])
        }
        XCTAssertEqual(books.filter { $0.title == "Le Horla" }.count, 2)
    }
}
