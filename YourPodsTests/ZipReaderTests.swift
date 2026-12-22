import XCTest
@testable import YourPods

final class ZipReaderTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    /// Une archive faite à la main : `deflate` compresse, sinon le fichier est rangé tel quel.
    private func archive(_ files: [(name: String, body: Data, deflate: Bool)], flags: Int = 0) throws -> URL {
        func le(_ value: Int, _ bytes: Int) -> Data { Data((0..<bytes).map { UInt8(value >> (8 * $0) & 0xff) }) }
        var body = Data(), index = Data()
        for file in files {
            let packed = file.deflate ? try (file.body as NSData).compressed(using: .zlib) as Data : file.body
            let name = Data(file.name.utf8), offset = body.count
            let common = le(20, 2) + le(flags, 2) + le(file.deflate ? 8 : 0, 2) + le(0, 8) + le(packed.count, 4) + le(file.body.count, 4) + le(name.count, 2)
            body += le(0x0403_4b50, 4) + common + le(3, 2) + name + Data([1, 2, 3]) + packed
            index += le(0x0201_4b50, 4) + le(20, 2) + common + le(0, 2) + le(0, 2) + le(0, 8) + le(offset, 4) + name
        }
        let end = le(0x0605_4b50, 4) + le(0, 4) + le(files.count, 2) + le(files.count, 2) + le(index.count, 4) + le(body.count, 4) + le(4, 2) + Data("note".utf8)
        let url = folder.appendingPathComponent("Candide.zip")
        try (body + index + end).write(to: url)
        return url
    }

    private func extract(_ url: URL) throws -> [URL] {
        try ZipReader.extract(url, to: folder.appendingPathComponent("sortie")) { $0.hasSuffix(".mp3") }
    }

    func test_storedAndCompressedFiles_comeOutWhole() throws {
        let big = Data((0..<3_000_000).map { UInt8($0 / 7 & 0xff) })
        let files = try extract(archive([("Candide/01 été.mp3", big, true), ("02.mp3", Data("deux".utf8), false),
                                         ("Candide/lisezmoi.txt", Data("non".utf8), false), ("Candide/", Data(), false), ("vide.mp3", Data(), false)]))
        XCTAssertEqual(files.map(\.lastPathComponent), ["01 été.mp3", "02.mp3", "vide.mp3"])
        XCTAssertEqual(try Data(contentsOf: files[0]), big)
        XCTAssertEqual(try Data(contentsOf: files[1]), Data("deux".utf8))
        XCTAssertEqual(files.map { $0.deletingLastPathComponent().lastPathComponent }, ["Candide", "Candide", "Candide"])
    }

    func test_noName_canLeaveTheFolder() throws {
        let files = try extract(archive([("../../dehors.mp3", Data("x".utf8), false), ("/racine.mp3", Data("x".utf8), false),
                                         ("__MACOSX/._a.mp3", Data("x".utf8), false)]))
        XCTAssertEqual(files.count, 2)
        for file in files { XCTAssertTrue(file.standardizedFileURL.path.hasPrefix(folder.appendingPathComponent("sortie").standardizedFileURL.path)) }
    }

    func test_damagedOrEncrypted_isRefused() throws {
        let good = try Data(contentsOf: archive([("a.mp3", Data(repeating: 7, count: 5_000), true)]))
        let url = folder.appendingPathComponent("x.zip")
        for bad in [Data(), Data("bonjour, ceci n'est pas une archive".utf8), good.dropFirst(10), good.prefix(good.count / 2)] {
            try Data(bad).write(to: url)
            XCTAssertThrowsError(try extract(url))
        }
        XCTAssertThrowsError(try extract(archive([("a.mp3", Data("x".utf8), false)], flags: 1)))
    }

    func test_theSite_keepsPagesOpen_andTakesBooks() {
        XCTAssertTrue(BookSite.isBook(address: URL(string: "https://exemple.org/a/Livre.MP3"), type: nil))
        XCTAssertTrue(BookSite.isBook(address: URL(string: "https://exemple.org/x?y"), type: "application/zip"))
        XCTAssertFalse(BookSite.isBook(address: URL(string: "https://exemple.org/livre-audio-gratuit-mp3/candide.html"), type: "text/html"))
    }
}
