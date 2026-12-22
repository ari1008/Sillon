import Foundation

/// La recherche et le parcours des livres de LibriVox.
struct LibriVoxCatalog: Sendable {
    enum Language: String, CaseIterable, Identifiable, Sendable {
        case french, all
        var id: String { rawValue }
        var title: String {
            switch self {
            case .french: String(localized: "books.language.french", defaultValue: "French")
            case .all: String(localized: "books.language.all", defaultValue: "All Languages")
            }
        }
    }

    struct Page: Sendable {
        let results: [PodcastSearchResult]
        let hasMore: Bool
    }

    static let pageSize = 30
    var session: URLSession = .shared

    /// Une page de livres, les plus écoutés d'abord. Une recherche vide parcourt tout le catalogue.
    func books(matching query: String, language: Language, page: Int = 1) async throws -> Page {
        guard let url = Self.searchURL(query: query, language: language, page: page) else { return Page(results: [], hasMore: false) }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.applyYourPodsUserAgent()
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw RSSError.httpError(http.statusCode)
        }
        return try Self.parse(data, page: page)
    }

    static func searchURL(query: String, language: Language, page: Int) -> URL? {
        var clauses = ["collection:librivoxaudio", "mediatype:audio"]
        if language == .french { clauses.append("language:(fre OR fra OR french)") }
        // Seuls les lettres et les chiffres passent : la recherche d'Internet Archive a sa propre syntaxe.
        let words = query.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty && !operators.contains($0) }
        clauses += words.map { "(title:\($0) OR creator:\($0))" }
        if words.isEmpty, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return nil }

        var components = URLComponents(string: "https://archive.org/advancedsearch.php")
        components?.queryItems = [URLQueryItem(name: "q", value: clauses.joined(separator: " AND "))]
            + ["identifier", "title", "creator", "description", "runtime"].map { URLQueryItem(name: "fl[]", value: $0) }
            + [URLQueryItem(name: "sort[]", value: "downloads desc"),
               URLQueryItem(name: "rows", value: String(pageSize)),
               URLQueryItem(name: "page", value: String(page)),
               URLQueryItem(name: "output", value: "json")]
        return components?.url
    }

    private static let operators: Set<String> = ["AND", "OR", "NOT", "TO"]

    static func parse(_ data: Data, page: Int) throws -> Page {
        let answer = try JSONDecoder().decode(Answer.self, from: data).response
        let results = answer.docs.filter { ArchiveBook.isValidIdentifier($0.identifier) }.map { book in
            PodcastSearchResult(title: book.title?.first ?? book.identifier,
                                feedUrl: ArchiveBook.feedURL(for: book.identifier),
                                artworkUrl: ArchiveBook.coverURL(for: book.identifier),
                                author: book.creator?.text,
                                genre: book.runtime?.first.flatMap(duration),
                                description: book.description?.text,
                                websiteUrl: nil)
        }
        return Page(results: results, hasMore: page * pageSize < answer.numFound)
    }

    /// « 8:05:21 » devient « 8 h 5 min » ; ce qui n'est pas une durée n'est pas montré.
    private static func duration(_ text: String) -> String? {
        ArchiveBook.seconds(from: text).map {
            Duration.seconds($0).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
        }
    }

    private struct Answer: Decodable {
        struct Response: Decodable { let numFound: Int; let docs: [Book] }
        struct Book: Decodable {
            let identifier: String
            let title, creator, description, runtime: ArchiveBook.Flexible?
        }
        let response: Response
    }
}

extension LibriVoxCatalog: PodcastSearchProvider {
    func search(_ query: String) async throws -> [PodcastSearchResult] {
        try await books(matching: query, language: .french).results
    }
}
