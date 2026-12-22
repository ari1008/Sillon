import Foundation
import os

/// Apple's public show rankings. The chart carries show IDs; the directory lookup supplies the RSS URLs.
actor AppleTopShows {
    struct Chart: Sendable {
        let market: String
        let shows: [PodcastSearchResult]
    }

    static let shared: AppleTopShows = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForResource = 15
        return AppleTopShows(session: URLSession(configuration: configuration))
    }()

    private static let logger = Logger(subsystem: "com.yourpods", category: "TopShows")
    private static let fallbackMarket = "us"
    private static let chartSize = 25

    private let session: URLSession
    private let resolver: AppleShowResolver
    private struct Load {
        let id = UUID()
        let task: Task<Chart, Error>
        var consumers = 0
    }

    private var charts: [String: Chart] = [:]
    private var loads: [String: Load] = [:]

    init(session: URLSession) {
        self.session = session
        self.resolver = AppleShowResolver(session: session)
    }

    /// Le classement général, ou celui d'une catégorie.
    func load(region: String?, category: PodcastCategory? = nil) async throws -> Chart {
        try Task.checkCancellation()
        let market = Self.marketCode(region)
        let key = category.map { "\(market)/\($0.rawValue)" } ?? market
        if let chart = charts[key] { return chart }

        // The two surfaces share a load until the last visible consumer leaves.
        var load = loads[key] ?? Load(task: Task { try await fetchChart(market: market, category: category) })
        load.consumers += 1
        loads[key] = load
        let id = load.id
        let task = load.task
        let result = await withTaskCancellationHandler {
            await task.result
        } onCancel: {
            Task { await self.cancelConsumer(key: key, id: id) }
        }
        if loads[key]?.id == id {
            loads[key] = nil
            if case .success(let chart) = result { charts[key] = chart }
        }
        try Task.checkCancellation()
        return try result.get()
    }

    private func cancelConsumer(key: String, id: UUID) {
        guard var load = loads[key], load.id == id else { return }
        load.consumers -= 1
        if load.consumers == 0 {
            loads[key] = nil
            load.task.cancel()
        } else {
            loads[key] = load
        }
    }

    private func fetchChart(market requestedMarket: String, category: PodcastCategory?) async throws -> Chart {
        let market: String
        let entries: [Entry]
        do {
            entries = try await fetchEntries(market: requestedMarket, category: category)
            market = requestedMarket
        } catch where requestedMarket != Self.fallbackMarket {
            try Task.checkCancellation()
            market = Self.fallbackMarket
            entries = try await fetchEntries(market: market, category: category)
        }

        var seenIDs = Set<Int>()
        let ranked = entries.prefix(Self.chartSize).compactMap { entry -> (id: Int, entry: Entry)? in
            guard let id = entry.id, id > 0, seenIDs.insert(id).inserted else { return nil }
            return (id, entry)
        }
        try Task.checkCancellation()
        let resolutions = await resolver.resolve(ranked.map(\.id), country: market)
        try Task.checkCancellation()
        if !ranked.isEmpty && resolutions.values.allSatisfy({ $0 == .unreachable }) {
            throw URLError(.badServerResponse)
        }

        var seenFeeds = Set<String>()
        let shows = ranked.compactMap { row -> PodcastSearchResult? in
            guard case .found(let show)? = resolutions[row.id],
                  let feed = show.feedUrl,
                  let title = row.entry.name ?? show.collectionName?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty, seenFeeds.insert(feed).inserted else { return nil }
            return PodcastSearchResult(title: title, feedUrl: feed,
                                       artworkUrl: Self.appleArtwork(show.artworkUrl600) ?? Self.appleArtwork(row.entry.artworkUrl100),
                                       author: row.entry.artistName ?? show.artistName,
                                       genre: nil, description: nil, websiteUrl: nil)
        }
        Self.logger.info("Loaded \(shows.count) Top Shows for \(market, privacy: .public)")
        return Chart(market: market, shows: shows)
    }

    private func fetchEntries(market: String, category: PodcastCategory?) async throws -> [Entry] {
        // Le flux récent d'Apple n'a pas de catégories ; celui d'iTunes, plus ancien, en a.
        let address = category.map { "https://itunes.apple.com/\(market)/rss/toppodcasts/limit=\(Self.chartSize)/genre=\($0.rawValue)/json" }
            ?? "https://rss.marketingtools.apple.com/api/v2/\(market)/podcasts/top/\(Self.chartSize)/podcasts.json"
        guard let url = URL(string: address) else { throw URLError(.badURL) }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.applyYourPodsUserAgent()
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        if category != nil { return try JSONDecoder().decode(CategoryResponse.self, from: data).feed.entry?.map(\.asEntry) ?? [] }
        return try JSONDecoder().decode(Response.self, from: data).feed.results
    }

    private static func marketCode(_ region: String?) -> String {
        guard let code = region?.lowercased(), code.utf8.count == 2,
              code.utf8.allSatisfy({ (97...122).contains($0) }) else { return fallbackMarket }
        return code
    }

    private static func appleArtwork(_ address: String?) -> String? {
        guard let address, let url = URL(string: address), url.scheme == "https",
              let host = url.host, host == "mzstatic.com" || host.hasSuffix(".mzstatic.com") else { return nil }
        return address
    }

    private struct Response: Decodable {
        struct Feed: Decodable { let results: [Entry] }
        let feed: Feed
    }

    /// Le flux d'iTunes range chaque valeur dans un « label ».
    private struct CategoryResponse: Decodable {
        struct Feed: Decodable { let entry: [Row]? }
        struct Label: Decodable { let label: String? }
        struct Identifier: Decodable {
            struct Attributes: Decodable {
                let id: String?
                private enum CodingKeys: String, CodingKey { case id = "im:id" }
            }
            let attributes: Attributes?
        }
        struct Row: Decodable {
            let id: Identifier?
            let name, artist: Label?
            let images: [Label]?
            private enum CodingKeys: String, CodingKey { case id, name = "im:name", artist = "im:artist", images = "im:image" }

            var asEntry: Entry {
                Entry(id: id?.attributes?.id.flatMap { Int($0) }, name: name?.label, artistName: artist?.label, artworkUrl100: images?.last?.label)
            }
        }
        let feed: Feed
    }

    private struct Entry: Decodable {
        let id: Int?
        let name: String?
        let artistName: String?
        let artworkUrl100: String?

        private enum CodingKeys: String, CodingKey { case id, name, artistName, artworkUrl100 }

        init(id: Int?, name: String?, artistName: String?, artworkUrl100: String?) {
            self.id = id
            self.name = name
            self.artistName = artistName
            self.artworkUrl100 = artworkUrl100
        }

        init(from decoder: Decoder) throws {
            let fields = try? decoder.container(keyedBy: CodingKeys.self)
            id = (try? fields?.decode(String.self, forKey: .id)).flatMap { Int($0) }
            let trimmedName = (try? fields?.decode(String.self, forKey: .name))?.trimmingCharacters(in: .whitespacesAndNewlines)
            name = trimmedName?.isEmpty == false ? trimmedName : nil
            artistName = try? fields?.decode(String.self, forKey: .artistName)
            artworkUrl100 = try? fields?.decode(String.self, forKey: .artworkUrl100)
        }
    }
}
