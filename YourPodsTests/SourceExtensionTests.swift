import CryptoKit
import XCTest
@testable import YourPods

final class SourceExtensionTests: XCTestCase {
    /// Répond aux adresses prévues ; toutes les autres sont en panne.
    private final class Site: URLProtocol {
        nonisolated(unsafe) static var pages: [String: String] = [:]
        nonisolated(unsafe) static var asked: [String] = []
        static let lock = NSLock()

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}
        override func startLoading() {
            let address = request.url!.absoluteString
            let page = Self.lock.withLock { Self.asked.append(address); return Self.pages[address] }
            let response = HTTPURLResponse(url: request.url!, statusCode: page == nil ? 404 : 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data((page ?? "").utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    private var folder: URL!
    private var session: URLSession!
    private let list = URL(string: "https://listes.exemple.org/moi/index.json")!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("extensions-\(UUID().uuidString)")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Site.self]
        session = URLSession(configuration: configuration)
        Site.pages = [:]
        Site.asked = []
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func info(_ id: String = "site", version: Int = 1, domains: [String] = ["exemple.org"], script: String = "") -> SourceExtension {
        SourceExtension(id: id, name: "Site", version: version, domains: domains, script: "site.js",
                        sha256: SHA256.hash(data: Data(script.utf8)).map { String(format: "%02x", $0) }.joined())
    }

    private func runner(_ script: String, domains: [String] = ["exemple.org"], limit: TimeInterval = 20) -> ExtensionRunner {
        ExtensionRunner(info: info(domains: domains), script: script, session: session, timeLimit: limit, cache: folder)
    }

    private func official(_ id: String) throws -> ExtensionRunner {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("extensions")
        struct Entry: Decodable { let id, name: String; let version: Int; let domains: [String]; let script: String }
        let entry = try XCTUnwrap(JSONDecoder().decode([Entry].self, from: Data(contentsOf: root.appendingPathComponent("extensions.json"))).first { $0.id == id })
        let info = SourceExtension(id: entry.id, name: entry.name, version: entry.version, domains: entry.domains, script: entry.script, sha256: "")
        XCTAssertTrue(info.isValid)
        return ExtensionRunner(info: info, script: try String(contentsOf: root.appendingPathComponent(entry.script), encoding: .utf8), session: session, cache: folder)
    }

    private func assertThrows<T>(_ expected: ExtensionError, isolation: isolated (any Actor)? = #isolation, _ work: () async throws -> T, line: UInt = #line) async {
        do { _ = try await work(); XCTFail("aucune erreur", line: line) }
        catch { XCTAssertEqual(error as? ExtensionError, expected, "\(error)", line: line) }
    }

    // MARK: - Ce qu'un script peut faire

    func test_script_onlyReachesTheSitesItDeclares() async throws {
        for address in ["https://autre.org/", "http://exemple.org/", "https://exemple.org.autre.org/", "https://a:b@exemple.org/",
                        "https://exemple.org:8080/", "file:///etc/hosts", "https://mauvaisexemple.org/"] {
            do {
                _ = try await runner("function search() { return { items: [{ id: '1', title: get('\(address)') }] } }").search("x")
                XCTFail(address)
            } catch ExtensionError.forbidden { } catch { XCTFail("\(address) : \(error)") }
        }
        XCTAssertEqual(Site.asked, [], "aucune de ces adresses n'a été demandée")

        Site.pages["https://livres.exemple.org/a"] = "Bonjour"
        let page = try await runner("function search() { return { items: [{ id: '1', title: get('https://livres.exemple.org/a') }] } }").search("x")
        XCTAssertEqual(page.items.first?.title, "Bonjour")
    }

    func test_redirect_toAnUndeclaredSite_isRefused() throws {
        let guardian = RedirectGuard(domains: ["exemple.org"])
        let task = session.dataTask(with: URL(string: "https://exemple.org")!)
        let response = try XCTUnwrap(HTTPURLResponse(url: URL(string: "https://exemple.org")!, statusCode: 302, httpVersion: nil, headerFields: nil))
        nonisolated(unsafe) var followed: [URL?] = []
        for target in ["https://www.exemple.org/b", "https://pistage.net/c"] {
            guardian.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: URLRequest(url: URL(string: target)!)) { followed.append($0?.url) }
        }
        XCTAssertEqual(followed, [URL(string: "https://www.exemple.org/b"), nil])
        XCTAssertEqual(guardian.refusedHost, "pistage.net")
    }

    func test_script_hasNothingButTheLanguage() async throws {
        let page = try await runner("""
        function search() {
          const names = ['window', 'document', 'XMLHttpRequest', 'fetch', 'require', 'process', 'localStorage', 'webkit'];
          return { items: [{ id: '1', title: names.filter((n) => typeof globalThis[n] !== 'undefined').join() }] };
        }
        """).search("x")
        XCTAssertEqual(page.items.first?.title, "")
    }

    func test_script_thatNeverEnds_isGivenUp() async {
        await assertThrows(.timeout) { try await runner("function search() { const end = Date.now() + 3000; while (Date.now() < end) {} return { items: [] } }", limit: 0.5).search("x") }
    }

    func test_script_thatBreaks_saysTheSiteChanged_andANetworkErrorStaysOne() async {
        for script in ["function search() { return null.x }", "syntaxe (", "", "function search() { return 3 }"] {
            do { _ = try await runner(script).search("x"); XCTFail(script) }
            catch ExtensionError.script { } catch { XCTFail("\(script) : \(error)") }
        }
        do { _ = try await runner("function search() { get('https://exemple.org/absent') }").search("x"); XCTFail("404 attendu") }
        catch RSSError.httpError(let code) { XCTAssertEqual(code, 404) } catch { XCTFail("\(error)") }
    }

    func test_get_keepsAPage_onlyWhenAsked() async throws {
        Site.pages["https://exemple.org/c"] = "x"
        let kept = runner("function search() { get('https://exemple.org/c', { days: 1 }); return { items: [] } }")
        _ = try await kept.search("a"); _ = try await kept.search("b")
        XCTAssertEqual(Site.asked.count, 1)
        let fresh = runner("function search() { get('https://exemple.org/c'); return { items: [] } }")
        _ = try await fresh.search("a"); _ = try await fresh.search("b")
        XCTAssertEqual(Site.asked.count, 3)
    }

    func test_text_readsHTML() async throws {
        let page = try await runner(#"function search() { return { items: [{ id: "1", title: text("<b>L&rsquo;&eacute;t&#233; &amp; l&#x2019;&OElig;uvre</b><script>non()</script><br/>&Agrave; suivre &inconnu;") }] } }"#).search("x")
        XCTAssertEqual(page.items.first?.title, "L’été & l’Œuvre\nÀ suivre &inconnu;")
    }

    func test_results_dropUndeclaredAddresses() {
        let item = ExtensionRunner.Item(id: "a", title: "A", cover: "https://pistage.net/a.jpg")
        let result = item.asSearchResult(from: info())
        XCTAssertNil(result?.artworkUrl)
        XCTAssertEqual(result.flatMap { ExtensionAddress($0.feedUrl) }, ExtensionAddress(extensionID: "site", kind: .book, value: "a"))
        XCTAssertNil(ExtensionRunner.Item(feed: "https://pistage.net/flux", title: "A").asSearchResult(from: info()))
    }

    // MARK: - Listes

    func test_list_dropsWhatIsNotSafe_andRefusesANewerFormat() throws {
        func entry(_ id: String, _ domain: String) -> String { #"{"id":"\#(id)","name":"N","version":1,"domains":["\#(domain)"],"script":"a.js","sha256":""}"# }
        let entries = [entry("bon", "exemple.org"), entry("../mal", "exemple.org"), entry("ip", "192.168.1.1"), entry("maison", "nas.local"),
                       entry("tout", "org"), entry("joker", "*.org")].joined(separator: ",")
        let list = try ExtensionList.decoded(Data(#"{"format":1,"name":"L","extensions":[\#(entries)]}"#.utf8))
        XCTAssertEqual(list.extensions.map(\.id), ["bon"])
        XCTAssertThrowsError(try ExtensionList.decoded(Data(#"{"format":2,"autre":true}"#.utf8))) { XCTAssertEqual($0 as? ExtensionError, .tooRecent) }
        XCTAssertThrowsError(try ExtensionList.decoded(Data("<html>".utf8))) { XCTAssertEqual($0 as? ExtensionError, .notAList) }
    }

    private func publish(_ info: SourceExtension, script: String) throws {
        Site.pages[list.absoluteString] = String(decoding: try JSONEncoder().encode(ExtensionList(format: 1, name: "Ma liste", extensions: [info])), as: UTF8.self)
        Site.pages["https://listes.exemple.org/moi/site.js"] = script
    }

    @MainActor
    func test_store_installs_updates_andAsksBeforeANewSite() async throws {
        let library = ExtensionLibrary(folder: folder)
        let store = ExtensionStore(library: library, session: session)
        try publish(info(script: "un"), script: "un")
        try await store.addList(" \(list.absoluteString) ")
        try await store.install(try XCTUnwrap(store.catalogs[list]?.extensions.first), from: list)
        XCTAssertEqual(try library.runner(for: "site").script, "un")
        XCTAssertEqual(ExtensionStore(library: library, session: session).installed.map(\.id), ["site"], "relu au démarrage suivant")

        try publish(info(version: 2, script: "deux"), script: "deux")
        await store.check(force: true)
        XCTAssertEqual(try library.runner(for: "site").script, "deux", "la mise à jour se fait seule")

        try publish(info(version: 3, domains: ["exemple.org", "autre.org"], script: "trois"), script: "trois")
        await store.check(force: true)
        XCTAssertEqual(store.installed("site")?.info.version, 2, "un site de plus demande un accord")
        XCTAssertEqual(store.installed("site").flatMap(store.update(for:))?.version, 3)

        try store.remove("site")
        XCTAssertThrowsError(try library.runner(for: "site")) { XCTAssertEqual($0 as? ExtensionError, .notInstalled("site")) }
    }

    @MainActor
    func test_store_refusesADamagedScript_andAnotherListsExtension() async throws {
        let store = ExtensionStore(library: ExtensionLibrary(folder: folder), session: session)
        try publish(info(script: "attendu"), script: "reçu")
        await assertThrows(.damaged) { try await store.install(self.info(script: "attendu"), from: self.list) }
        XCTAssertEqual(store.installed, [])
        try publish(info(script: "a"), script: "a")
        try await store.install(info(script: "a"), from: list)
        await assertThrows(.damaged) { try await store.install(self.info(version: 9, script: "a"), from: URL(string: "https://listes.exemple.org/autre/index.json")!) }
    }

    // MARK: - Adresses

    func test_address_roundTrips_andIsABookOnlyForABook() throws {
        let book = ExtensionAddress(extensionID: "audiocite", kind: .book, value: "contes/été – à l’eau.html")
        XCTAssertEqual(ExtensionAddress(book.url), book)
        XCTAssertEqual(ExtensionAddress(URLSanitizer.sanitize(book.url.uppercased().replacingOccurrences(of: "HTTPS://", with: "https://"))
            .replacingOccurrences(of: "AUDIOCITE/LIVRE", with: "audiocite/livre")), book, "l'identifiant résiste à la casse")
        XCTAssertTrue(BookFeed.isBook(book.url))
        let category = ExtensionAddress(extensionID: "audiocite", kind: .category, value: "contes")
        XCTAssertFalse(BookFeed.isBook(category.url))
        XCTAssertTrue(BookFeed.keepsEveryChapter(category.url))
        for bad in ["https://exemple.org/audiocite/livre/61", "https://extension.sillon.invalid/a/livre/6", "https://extension.sillon.invalid/a/livre/zz", "https://extension.sillon.invalid/a/autre/61"] {
            XCTAssertNil(ExtensionAddress(bad), bad)
        }
        XCTAssertFalse(BookFeed.keepsEveryChapter("https://exemple.org/flux.xml"))
    }

    // MARK: - Suivre des nouveautés

    private func feed(_ kind: ExtensionAddress.Kind, _ value: String, script: String) throws -> ExtensionFeed {
        let library = ExtensionLibrary(folder: folder)
        let held = info(script: script)
        try library.saveScript(Data(script.utf8), for: held)
        try library.save(.init(installed: [InstalledExtension(info: held, list: list)]))
        return try ExtensionFeed(address: ExtensionAddress(extensionID: "site", kind: kind, value: value), library: library, session: session, runnerSession: session)
    }

    private static let shelf = """
    const books = JSON.parse(get("https://exemple.org/rayon"));
    function categories() { return [{ id: "contes", name: "Contes" }] }
    function browse(c, page, recent) { if (!recent) throw 1; return { items: books.map((b) => ({ id: b, title: "Livre " + b })) } }
    function book(id) {
      if (id === "zip") return { title: "Zip", unavailable: "ZIP" };
      get("https://exemple.org/" + id);
      return { title: "Livre " + id, author: "Autrice", date: "2026-12-20",
        chapters: [1, 2].map((n) => ({ title: "Chapitre " + n, url: "https://exemple.org/" + id + n + ".mp3", duration: 60 })) };
    }
    """

    func test_follow_takesTheLatest_thenOnlyWhatIsNew_andForgetsNothing() async throws {
        let ids = (1...14).map { "b\($0)" }
        for id in ids + ["neuf"] { Site.pages["https://exemple.org/\(id)"] = "" }
        Site.pages["https://exemple.org/rayon"] = String(decoding: try JSONEncoder().encode(ids), as: UTF8.self)
        let feed = try feed(.category, "contes", script: Self.shelf)
        let first = try await feed.fetch()
        XCTAssertEqual(first.podcast.title, "Contes – Site")
        XCTAssertEqual(first.episodes.count, 20, "dix livres de deux chapitres")
        XCTAssertEqual(first.episodes.prefix(3).map(\.title), ["Livre b1 – Chapitre 1", "Livre b1 – Chapitre 2", "Livre b2 – Chapitre 1"])
        let dates = first.episodes.compactMap(\.pubDate)
        XCTAssertEqual(dates, dates.sorted(by: >), "les livres d'un même jour ne se mélangent pas")
        XCTAssertEqual(Set(dates).count, 20)

        // Le rayon avance : un nouveau livre, un ZIP, et les anciens ont quitté la page.
        Site.pages["https://exemple.org/rayon"] = #"["neuf","zip","b1"]"#
        let second = try await feed.fetch()
        XCTAssertEqual(second.episodes.first?.title, "Livre neuf – Chapitre 1")
        XCTAssertEqual(second.episodes.count, 22)
        XCTAssertTrue(Set(first.episodes.map(\.guid)).isSubset(of: Set(second.episodes.map(\.guid))))
        XCTAssertEqual(second.episodes.dropFirst(2).map(\.pubDate), first.episodes.map(\.pubDate))

        Site.asked = []
        _ = try await feed.fetch()
        XCTAssertFalse(Site.asked.contains { !$0.hasSuffix("/rayon") }, "un livre connu n'est pas redemandé au site")
    }

    func test_follow_retriesABookThatFailed() async throws {
        Site.pages["https://exemple.org/rayon"] = #"["b1","b2"]"#
        Site.pages["https://exemple.org/b1"] = ""
        let feed = try feed(.category, "contes", script: Self.shelf)
        let first = try await feed.fetch()
        XCTAssertEqual(first.episodes.count, 2)
        Site.pages["https://exemple.org/b2"] = ""
        let second = try await feed.fetch()
        XCTAssertEqual(second.episodes.count, 4)
    }

    func test_book_isAShow_inReadingOrder_withoutUndeclaredSounds() async throws {
        let feed = try feed(.book, "7", script: """
        function book(id) { return { title: "Livre " + id, cover: "https://pistage.net/a.jpg", chapters: [
          { title: "Un", url: "https://exemple.org/1.mp3", duration: 61.4 }, { title: "Mal", url: "https://pistage.net/2.mp3" }, { title: "Deux", url: "https://exemple.org/2.mp3" }] } }
        """)
        let (podcast, episodes) = try await feed.fetch()
        XCTAssertEqual(podcast.title, "Livre 7")
        XCTAssertNil(podcast.logoUrl)
        XCTAssertEqual(episodes.map(\.title), ["Un", "Deux"])
        XCTAssertEqual(episodes.map(\.durationSeconds), [61, nil])
        XCTAssertEqual(episodes.compactMap(\.pubDate), episodes.compactMap(\.pubDate).sorted())
    }

    // MARK: - Les extensions publiées

    func test_audiocite_searchesTheCatalogue_withoutAccents() async throws {
        Site.pages["https://www.audiocite.net/catalogue.html"] = """
        <span class="bolder">Zweig </span> -  Stefan : "<a href="livres-audio-gratuits-romans/zweig-l-ete.html">L'&Eacute;t&eacute;</a>" (romans)<br/>
        <span class="bolder">Verne </span> -  Jules : "<a href="livres-audio-gratuits-romans/verne.html">Le Rayon vert</a>" (romans)<br/>
        """
        let page = try await official("audiocite").search("l’été zweig")
        XCTAssertEqual(page.items.map(\.title), ["L'Été"])
        XCTAssertEqual(page.items.first?.author, "Stefan Zweig")
        XCTAssertEqual(page.more, false)
    }

    func test_audiocite_readsAShelf_andItsThreeKindsOfBooks() async throws {
        let site = "https://www.audiocite.net/"
        Site.pages[site + "livres-audio-gratuits-romans/index.html"] = """
        <a href="page2.html" accesskey="">Suivante</a><div id="1"></div><img src="../illustrationlivres/Pochette-42.jpg"/>
        <span class="titrenouveaute">Un roman</span> - <span class="auteurnouveaute"><a href="#">Une autrice</a></span>
        <div class="extraitnouveaute">R&eacute;sum&eacute;.<br/>Durée: <span class="bolder">1h37min</span></div>
        <a href="../livres-audio-gratuits-romans/un-roman.html" accesskey="f" class="btn">Voir la fiche</a>
        """
        let runner = try official("audiocite")
        let shelf = try await runner.browse("romans")
        XCTAssertEqual(shelf, .init(items: [.init(id: "livres-audio-gratuits-romans/un-roman.html", title: "Un roman", author: "Une autrice", description: "Résumé.",
                                                  cover: site + "illustrationlivres/Pochette-42.jpg", duration: 5820)], more: true))

        func page(_ link: String) -> String {
            """
            <h1><a href="#">Une autrice</a></h1><h1>Un roman</h1><span>Publication : 2025-01-20</span>Livre audio de <span class="bolder">01h05min</span>
            <a href="\(link)" class="btntele">Télécharger</a><div class="paragraphes">Texte</div><a id="com"></a><a href="https://archive.org/download/autre/autre.mp3">x</a>
            """
        }
        Site.pages[site + "a"] = page("https://www.archive.org/download/x/Un%20roman.mp3")
        Site.pages[site + "b"] = page("https://archive.org/compress/un-roman_1/formats=VBR%20MP3&file=/un-roman_1.zip")
        Site.pages[site + "c"] = page("../download.php?id=10752")
        let sound = try await runner.book("a"), archive = try await runner.book("b"), zip = try await runner.book("c")
        XCTAssertEqual(sound.chapters, [.init(title: "Un roman", url: "https://www.archive.org/download/x/Un%20roman.mp3", duration: 3900)])
        XCTAssertEqual(sound.author, "Une autrice")
        XCTAssertEqual(sound.date, "2025-01-20")
        XCTAssertEqual(archive.archive, "un-roman_1")
        XCTAssertNotNil(zip.unavailable)
    }

    func test_internetArchive_givesBooksTheAppAlreadyReads() async throws {
        let runner = try official("internet-archive")
        do { _ = try await runner.search("Verne) OR (x:y", recent: true); XCTFail("404 attendu") } catch {}
        let asked = try XCTUnwrap(Site.asked.last.flatMap(URLComponents.init(string:))?.queryItems)
        XCTAssertTrue(try XCTUnwrap(asked.first { $0.name == "q" }?.value).hasSuffix("(title:Verne OR creator:Verne) AND (title:x OR creator:x) AND (title:y OR creator:y)"))
        XCTAssertEqual(asked.first { $0.name == "sort[]" }?.value, "addeddate desc")
        Site.pages[try XCTUnwrap(Site.asked.last)] = #"{"response":{"numFound":120,"docs":[{"identifier":"le-dindon","title":["Le Dindon"],"creator":["Feydeau","X"]}]}}"#
        let page = try await runner.search("Verne) OR (x:y", recent: true)
        XCTAssertEqual(page.more, true)
        let result = try XCTUnwrap(page.items.first?.asSearchResult(from: runner.info))
        XCTAssertEqual(ArchiveBook.identifier(fromFeedURL: result.feedUrl), "le-dindon")
        XCTAssertEqual(result.author, "Feydeau, X")
    }
}
