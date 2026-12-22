import CryptoKit
import Foundation

/// L'adresse de « flux » d'un livre d'extension, ou des nouveautés d'un rayon ou d'une recherche que l'on suit.
///
/// Elle dit tout ce qu'il faut pour retrouver le livre : la synchronisation la transporte telle quelle, et l'autre appareil
/// n'a besoin que de l'extension. L'identifiant est écrit en hexadécimal pour résister à tout ce qui normalise les adresses.
struct ExtensionAddress: Equatable, Sendable {
    enum Kind: String, Sendable { case book = "livre", category = "rayon", search = "recherche" }

    static let host = "extension.sillon.invalid"
    let extensionID: String
    let kind: Kind
    let value: String

    var url: String {
        "https://\(Self.host)/\(extensionID)/\(kind.rawValue)/" + value.utf8.map { String(format: "%02x", $0) }.joined()
    }

    init(extensionID: String, kind: Kind, value: String) {
        self.extensionID = extensionID
        self.kind = kind
        self.value = value
    }

    init?(_ feedURL: String) {
        guard let components = URLComponents(string: feedURL), components.host?.lowercased() == Self.host else { return nil }
        let path = components.path.split(separator: "/").map(String.init)
        guard path.count == 3, let kind = Kind(rawValue: path[1]), !path[2].isEmpty, path[2].utf8.count.isMultiple(of: 2) else { return nil }
        let digits = Array(path[2])
        let bytes = stride(from: 0, to: digits.count, by: 2).compactMap { UInt8(String(digits[$0...($0 + 1)]), radix: 16) }
        guard bytes.count * 2 == digits.count, let value = String(bytes: bytes, encoding: .utf8) else { return nil }
        self.init(extensionID: path[0], kind: kind, value: value)
    }
}

/// Lit un livre d'extension, ou les nouveautés que l'on suit, comme s'il s'agissait d'une émission. Téléchargement
/// automatique, notifications et reprise viennent alors de l'app, sans rien de particulier aux extensions.
struct ExtensionFeed: Sendable {
    typealias Feed = (podcast: ParsedPodcast, episodes: [ParsedEpisode])

    /// Au premier passage on prend les derniers livres ; ensuite, seulement ceux qui sont apparus depuis.
    static let booksPerVisit = 10
    static let maximumBooks = 100
    /// On ne redemande pas à un site ses nouveautés plus d'une fois par heure.
    static let followInterval: TimeInterval = 3600

    let address: ExtensionAddress
    let runner: ExtensionRunner
    let session: URLSession
    let followed: FollowedBooks

    init(address: ExtensionAddress, library: ExtensionLibrary = .shared, session: URLSession, runnerSession: URLSession = ExtensionRunner.session) throws {
        self.address = address
        self.session = session
        runner = try library.runner(for: address.extensionID, session: runnerSession)
        followed = FollowedBooks(library: library)
    }

    static func refreshInterval(for address: ExtensionAddress) -> TimeInterval {
        address.kind == .book ? BookFeed.refreshInterval : followInterval
    }

    func fetch(now: Date = .now) async throws -> Feed {
        address.kind == .book ? try await book() : try await news(now: now)
    }

    // MARK: - Un livre

    private func book() async throws -> Feed {
        let book = try await runner.book(address.value)
        if let reason = book.unavailable { throw ExtensionError.script(reason) }
        let chapters = try await chapters(of: book)
        guard !chapters.isEmpty else { throw RSSError.emptyFeed }

        var podcast = ParsedPodcast()
        podcast.title = book.title ?? runner.info.name
        podcast.author = book.author
        podcast.description = book.description
        podcast.logoUrl = runner.info.allowed(book.cover)
        podcast.website = runner.info.allowed(book.page)
        podcast.language = runner.info.language
        podcast.showType = "serial"
        let episodes = chapters.enumerated().map { index, chapter in
            var episode = ParsedEpisode()
            episode.guid = "\(address.url)#\(index)"
            episode.title = chapter.title
            episode.audioUrl = chapter.url
            episode.durationSeconds = chapter.seconds
            episode.pubDate = BookFeed.date(forChapter: index)
            episode.episodeNumber = Double(index + 1)
            episode.feedItemIndex = index
            return episode
        }
        return (podcast, episodes)
    }

    private func chapters(of book: ExtensionRunner.Book) async throws -> [FollowedBooks.Chapter] {
        if let identifier = book.archive {
            guard ArchiveBook.isValidIdentifier(identifier), runner.info.allowed(ArchiveBook.feedURL(for: identifier)) != nil else { throw RSSError.emptyFeed }
            return try await ArchiveBook.fetch(identifier: identifier, session: session).episodes.compactMap { episode in
                episode.audioUrl.map { .init(title: episode.title, url: $0, seconds: episode.durationSeconds) }
            }
        }
        return (book.chapters ?? []).compactMap { chapter in
            runner.info.allowed(chapter.url).map {
                .init(title: chapter.title, url: $0, seconds: chapter.duration.flatMap { $0 > 0 && $0 < 1_000_000 ? Int($0) : nil })
            }
        }
    }

    // MARK: - Les nouveautés

    private func news(now: Date) async throws -> Feed {
        let page = address.kind == .category
            ? try await runner.browse(address.value, recent: true) : try await runner.search(address.value, recent: true)
        var record = followed.record(for: address)
        let isFirstVisit = record.seen.isEmpty
        let unseen = page.items.filter { item in item.id.map { !record.seen.contains($0) } ?? (item.feed.map { !record.seen.contains($0) } ?? false) }
        let fresh = Array(unseen.prefix(Self.booksPerVisit))

        var failed: Set<String> = []
        var added: [(day: Date, book: FollowedBooks.Book)] = []
        for item in fresh {
            guard let key = item.id ?? item.feed else { continue }
            do {
                let (details, chapters) = try await read(item)
                record.seen.insert(key)
                guard !chapters.isEmpty else { continue }
                let day = details.date.flatMap(Self.day).map { min($0, now) } ?? now
                added.append((day, .init(key: key, title: details.title ?? item.title, author: details.author ?? item.author,
                                         description: details.description ?? item.description,
                                         cover: runner.info.allowed(details.cover ?? item.cover), date: day, chapters: chapters)))
            } catch where !isFirstVisit || !added.isEmpty {
                // Ce livre sera redemandé à la prochaine visite ; les autres n'ont pas à attendre.
                failed.insert(key)
            }
        }
        if isFirstVisit { record.seen.formUnion(Set(page.items.compactMap { $0.id ?? $0.feed }).subtracting(failed)) }
        record.add(added.reversed().sorted { $0.day < $1.day }.map(\.book))
        try followed.save(record, for: address)

        var podcast = ParsedPodcast()
        podcast.title = try await title()
        podcast.author = runner.info.name
        podcast.description = runner.info.summary
        podcast.logoUrl = record.books.last { $0.cover != nil }?.cover
        podcast.language = runner.info.language
        return (podcast, episodes(of: record))
    }

    private func read(_ item: ExtensionRunner.Item) async throws -> (ExtensionRunner.Book, [FollowedBooks.Chapter]) {
        var details = ExtensionRunner.Book()
        if let id = item.id {
            details = try await runner.book(id)
            if details.unavailable != nil { return (details, []) }
        } else {
            // Un flux que l'app sait lire toute seule : seuls les livres d'Internet Archive ont leur place ici.
            details.archive = item.feed.flatMap(ArchiveBook.identifier(fromFeedURL:))
        }
        return (details, try await chapters(of: details))
    }

    private func episodes(of record: FollowedBooks.Record) -> [ParsedEpisode] {
        var episodes: [ParsedEpisode] = []
        for book in record.books.reversed() {
            for (index, chapter) in book.chapters.enumerated() {
                var episode = ParsedEpisode()
                episode.guid = "\(address.url)#\(book.key)#\(index)"
                episode.title = book.chapters.count == 1 || chapter.title.localizedCaseInsensitiveContains(book.title)
                    ? (book.chapters.count == 1 ? book.title : chapter.title) : "\(book.title) – \(chapter.title)"
                episode.description = [book.author, book.description].compactMap { $0 }.joined(separator: "\n\n")
                episode.audioUrl = chapter.url
                episode.imageUrl = book.cover
                episode.durationSeconds = chapter.seconds
                // Les plus récents d'abord : le premier chapitre est donc le plus récent de son livre.
                episode.pubDate = book.date.addingTimeInterval(-Double(index) * 60)
                episode.feedItemIndex = episodes.count
                episodes.append(episode)
            }
        }
        return episodes
    }

    private func title() async throws -> String {
        if address.kind == .search { return "\(address.value) – \(runner.info.name)" }
        let name = try await runner.categories().first { $0.id == address.value }?.name ?? address.value
        return "\(name) – \(runner.info.name)"
    }

    private static func day(_ text: String) -> Date? { try? Date(text, strategy: .iso8601.year().month().day()) }
}

/// Les livres déjà vus dans un rayon ou une recherche que l'on suit. Un site ne montre que ses derniers livres : sans cette
/// mémoire, les précédents disparaîtraient de la bibliothèque.
struct FollowedBooks: Sendable {
    struct Chapter: Codable, Equatable, Sendable {
        let title, url: String
        var seconds: Int?
    }

    struct Book: Codable, Equatable, Sendable {
        let key, title: String
        var author, description, cover: String?
        /// La date de son premier chapitre.
        var date: Date
        let chapters: [Chapter]
    }

    struct Record: Codable, Equatable, Sendable {
        /// Du plus ancien au plus récent.
        private(set) var books: [Book] = []
        var seen: Set<String> = []

        /// Les chapitres se suivent d'une minute : chaque livre commence après le précédent, pour que deux livres parus le même
        /// jour ne se mélangent pas.
        mutating func add(_ new: [Book]) {
            for var book in new {
                if let last = books.last { book.date = max(book.date, last.date.addingTimeInterval(Double(book.chapters.count + 1) * 60)) }
                books.append(book)
            }
            books = Array(books.suffix(ExtensionFeed.maximumBooks))
        }
    }

    let folder: URL
    static let shared = FollowedBooks(library: .shared)

    init(library: ExtensionLibrary) { folder = library.folder.appendingPathComponent("suivis", isDirectory: true) }

    private func file(_ address: ExtensionAddress) -> URL {
        let name = SHA256.hash(data: Data(address.url.utf8)).map { String(format: "%02x", $0) }.joined()
        return folder.appendingPathComponent("\(name).json")
    }

    func record(for address: ExtensionAddress) -> Record {
        (try? Data(contentsOf: file(address))).flatMap { try? JSONDecoder().decode(Record.self, from: $0) } ?? Record()
    }

    func save(_ record: Record, for address: ExtensionAddress) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(record).write(to: file(address), options: .atomic)
    }

    func forget(_ address: ExtensionAddress) { try? FileManager.default.removeItem(at: file(address)) }
}

extension ExtensionRunner.Item {
    /// Le résultat tel que la recherche et l'aperçu le connaissent, ou nil si l'extension renvoie vers un site non déclaré.
    func asSearchResult(from info: SourceExtension) -> PodcastSearchResult? {
        guard let address = id.map({ ExtensionAddress(extensionID: info.id, kind: .book, value: $0).url }) ?? info.allowed(feed) else { return nil }
        return PodcastSearchResult(
            title: title, feedUrl: address, artworkUrl: info.allowed(cover), author: author,
            genre: duration.flatMap { $0 > 0 && $0 < 1_000_000 ? Duration.seconds($0).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated)) : nil },
            description: description, websiteUrl: nil)
    }
}
