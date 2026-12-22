import XCTest
@testable import YourPods

/// Les livres de LibriVox, lus sur Internet Archive : la recherche, la fiche d'un livre et ce que l'app en fait.
final class LibriVoxTests: XCTestCase {

    // MARK: - Adresses

    func test_identifier_isReadFromTheBookPageOnly() {
        XCTAssertEqual(ArchiveBook.identifier(fromFeedURL: "https://archive.org/details/contes_temps_passe_librivox"), "contes_temps_passe_librivox")
        XCTAssertEqual(ArchiveBook.identifier(fromFeedURL: "https://www.archive.org/details/a.b-c/"), "a.b-c")
        for other in ["https://archive.org/details/", "https://archive.org/download/x", "https://archive.org/details/a/b",
                      "https://exemple.org/details/x", "ftp://archive.org/details/x", "https://archive.org/details/caf%C3%A9", ""] {
            XCTAssertNil(ArchiveBook.identifier(fromFeedURL: other), other)
        }
    }

    // MARK: - Recherche

    func test_search_sendsOnlyWords_andTheLanguage() throws {
        let url = try XCTUnwrap(LibriVoxCatalog.searchURL(query: "l'Île (Verne) OR *", language: .french, page: 2))
        let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(items.first { $0.name == "q" }?.value,
                       "collection:librivoxaudio AND mediatype:audio AND language:(fre OR fra OR french)"
                       + " AND (title:l OR creator:l) AND (title:Île OR creator:Île) AND (title:Verne OR creator:Verne)")
        XCTAssertEqual(items.first { $0.name == "page" }?.value, "2")
    }

    func test_emptySearch_browsesTheCatalog_butSymbolsAloneSearchNothing() {
        XCTAssertNotNil(LibriVoxCatalog.searchURL(query: "  ", language: .all, page: 1))
        XCTAssertNil(LibriVoxCatalog.searchURL(query: "?!", language: .all, page: 1))
    }

    func test_searchAnswer_becomesResults() throws {
        let json = """
        {"response":{"numFound":31,"start":0,"docs":[
          {"identifier":"conte_librivox","title":"Contes","creator":["Perrault","Grimm"],"runtime":"2:32:44","description":["Un livre."]},
          {"identifier":"é mauvais","title":"Non"},
          {"identifier":"sans_titre"}]}}
        """
        let page = try LibriVoxCatalog.parse(Data(json.utf8), page: 1)
        XCTAssertEqual(page.results.map(\.title), ["Contes", "sans_titre"])
        XCTAssertEqual(page.results[0].feedUrl, "https://archive.org/details/conte_librivox")
        XCTAssertEqual(page.results[0].author, "Perrault, Grimm")
        XCTAssertNotNil(page.results[0].genre)
        XCTAssertTrue(page.hasMore)
        XCTAssertFalse(try LibriVoxCatalog.parse(Data(json.utf8), page: 2).hasMore)
    }

    // MARK: - Fiche d'un livre

    private static let item = """
    {"metadata":{"title":"Contes","creator":"Charles Perrault","description":"<p>Des contes.</p>","language":"fre"},
     "files":[
      {"name":"contes_10_64kb.mp3","source":"derivative","format":"64Kbps MP3","original":"contes_10.mp3","title":"Dix","track":"10/10","length":"60"},
      {"name":"contes_10.mp3","source":"original","format":"128Kbps MP3","title":"Dix","track":"10/10","length":"01:01"},
      {"name":"contes_02 été.mp3","source":"original","format":"128Kbps MP3","title":"Deux","track":"2/10","length":"495.63"},
      {"name":"contes_01_64kb.mp3","source":"derivative","format":"64Kbps MP3","original":"contes_01.wav","title":"Un","track":1,"length":"1:02:03"},
      {"name":"contes.jpg","source":"original","format":"JPEG","size":"900"},
      {"name":"__ia_thumb.jpg","source":"original","format":"JPEG","size":"9999"},
      {"name":"contes_meta.xml","source":"original","format":"Metadata"}]}
    """

    func test_book_hasOneEpisodePerChapter_inReadingOrder() throws {
        let (podcast, episodes) = try ArchiveBook.parse(Data(Self.item.utf8), identifier: "contes")
        XCTAssertEqual(podcast.title, "Contes")
        XCTAssertEqual(podcast.author, "Charles Perrault")
        XCTAssertEqual(podcast.logoUrl, "https://archive.org/download/contes/contes.jpg")
        XCTAssertEqual(episodes.map(\.title), ["Un", "Deux", "Dix"])
        XCTAssertEqual(episodes.map(\.durationSeconds), [3723, 496, 61])
        XCTAssertEqual(episodes[1].audioUrl, "https://archive.org/download/contes/contes_02%20%C3%A9t%C3%A9.mp3")
        XCTAssertEqual(episodes[2].audioUrl, "https://archive.org/download/contes/contes_10.mp3", "le 128 kbit/s passe avant le 64")
        XCTAssertEqual(Set(episodes.map(\.guid)).count, 3)
        XCTAssertEqual(episodes.compactMap(\.pubDate), episodes.compactMap(\.pubDate).sorted())
        XCTAssertEqual(episodes.map(\.feedItemIndex), [0, 1, 2])
    }

    func test_book_withoutSound_isRefused() {
        XCTAssertThrowsError(try ArchiveBook.parse(Data(#"{"metadata":{"title":"X"},"files":[]}"#.utf8), identifier: "x"))
        XCTAssertThrowsError(try ArchiveBook.parse(Data("{}".utf8), identifier: "x"), "Internet Archive répond {} pour un livre inconnu")
    }

    func test_duration_readsEveryFormat() {
        XCTAssertEqual(ArchiveBook.seconds(from: "495.63"), 496)
        XCTAssertEqual(ArchiveBook.seconds(from: "08:15"), 495)
        XCTAssertEqual(ArchiveBook.seconds(from: "1:02:03"), 3723)
        for bad in ["", "abc", "1:2:3:4", "0", "nan", "inf", "-4"] { XCTAssertNil(ArchiveBook.seconds(from: bad), bad) }
    }

    // MARK: - Écoute

    func test_nextChapter_followsTheBook_andSkipsWhatWasHeard() {
        let chapters = (0..<4).map { index -> Episode in
            let episode = Episode(guid: "c\(index)", title: "Chapitre \(index)", audioUrl: "https://exemple.org/\(index).mp3")
            episode.feedItemIndex = index
            return episode
        }
        chapters[1].isPlayed = true
        let shuffled = [chapters[3], chapters[0], chapters[2], chapters[1]]
        XCTAssertEqual(BookFeed.nextChapter(after: "c0", in: shuffled)?.guid, "c2")
        XCTAssertNil(BookFeed.nextChapter(after: "c3", in: shuffled))
        XCTAssertNil(BookFeed.nextChapter(after: "inconnu", in: shuffled))
    }

    // MARK: - Sources

    func test_sourceSelection_keepsWhatIsOff_soANewSourceStartsOn() {
        var selection = SourceSelection()
        XCTAssertEqual(selection.enabled, AudioSource.allCases.filter(\.isSearchable))
        XCTAssertFalse(selection.enabled.contains(.litterature), "le site refuse les robots : la recherche ne l'interroge jamais")
        selection[.librivox] = false
        XCTAssertEqual(SourceSelection(rawValue: selection.rawValue), selection)
        XCTAssertFalse(selection.enabled.contains(.librivox))
        XCTAssertEqual(SourceSelection(rawValue: "disparue,podcasts")?.disabled, [.podcasts])
    }

    func test_search_showsEverySource_evenWhenOneFails() async {
        struct Broken: Error {}
        let answers = await SourceResults.search("mot", in: [
            SearchTarget(id: "a", title: "A") { _ in throw Broken() },
            SearchTarget(id: "b", title: "B") { query in
                [PodcastSearchResult(title: "Livre \(query)", feedUrl: "u", artworkUrl: nil, author: nil, genre: nil, description: nil, websiteUrl: nil)]
            }
        ])
        XCTAssertEqual(answers.map(\.id), ["a", "b"])
        XCTAssertNotNil(answers[0].error)
        XCTAssertEqual(answers[1].results.map(\.title), ["Livre mot"])
    }
}
