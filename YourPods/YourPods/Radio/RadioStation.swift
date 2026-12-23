import Foundation

/// Une radio en direct, telle que l'annuaire Radio Browser la décrit.
struct RadioStation: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let name: String
    let stream: URL
    /// Les images proposées par l'annuaire, la première qui s'affiche sert de logo.
    var logos: [URL]
    let country: String
    let tags: [String]

    /// Ce que joue la radio, en deux mots, dans la langue de l'app quand le genre est connu.
    var genres: String {
        let words = tags.flatMap { $0.lowercased().split { !$0.isLetter && !$0.isNumber } }
        let known = RadioGenre.allCases.filter { words.contains(Substring($0.rawValue)) || words.contains(Substring($0.rawValue + "s")) }.prefix(2).map { String(localized: $0.title) }
        return known.isEmpty ? tags.first { $0.count > 2 }?.localizedCapitalized ?? "" : known.joined(separator: " · ")
    }
}

extension RadioStation {
    /// Une fiche de l'annuaire. Rien quand l'appareil ne saurait pas la jouer.
    init?(_ entry: RadioBrowserEntry) {
        let name = entry.name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !name.isEmpty, !["OGG", "OPUS", "FLAC"].contains(where: entry.codec.uppercased().contains),
              let stream = Self.web(entry.url_resolved) ?? Self.web(entry.url) else { return nil }
        self.init(id: entry.stationuuid, name: name, stream: stream, logos: [Self.picture(entry.favicon)].compactMap(\.self), country: entry.countrycode.uppercased(),
                  tags: entry.tags.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !Self.technical.contains($0.lowercased()) })
    }

    private static let technical: Set<String> = ["aac", "aac+", "mp3", "hls", "m3u8", "hd", "hifi", "music", "radio"]

    private static func web(_ text: String?) -> URL? {
        guard let url = text.flatMap({ URL(string: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }),
              ["http", "https"].contains(url.scheme?.lowercased()), url.host() != nil else { return nil }
        return url
    }

    /// Le système ne dessine pas les SVG : Wikimedia, qui en a beaucoup, donne aussi l'image en PNG.
    private static func picture(_ text: String?) -> URL? {
        guard let url = web(text) else { return nil }
        let parts = url.path().split(separator: "/")
        guard url.host() == "upload.wikimedia.org", url.pathExtension.lowercased() == "svg", parts.count == 5, parts[0] == "wikipedia" else { return url }
        return URL(string: "https://upload.wikimedia.org/wikipedia/\(parts[1])/thumb/\(parts[2])/\(parts[3])/\(parts[4])/250px-\(parts[4]).png")
    }

    /// RTL, RTL2 et Fun Radio publient aussi un flux qui remonte quatre heures en arrière.
    static func longer(_ stream: URL) -> URL? {
        let host = stream.host()?.lowercased() ?? "", path = stream.path().lowercased()
        var name: String?
        if ["icecast.rtl.fr", "icecast.rtl2.fr", "icecast.funradio.fr"].contains(host) {
            name = ["/rtl-": "grouprtl", "/rtl2-": "grouprtl2", "/fun-": "groupfun"].first { path.hasPrefix($0.key + "1-44-") }?.value
        } else if host == "live.m6radio.quortex.io" {
            name = ["grouprtl", "grouprtl2", "groupfun"].first { path.contains("/\($0)/national/") }
        }
        return name.flatMap { URL(string: "https://live.m6radio.quortex.io/webpHJPXnXrN7B6J7Q8mcqmxP/\($0)/national/long/audio-64000/index.m3u8") }
    }

    /// L'annuaire a souvent plusieurs fiches pour une même radio : une seule reste, à la place de la plus écoutée, avec un logo et une
    /// adresse chiffrée si l'une des fiches en a.
    static func merged(_ stations: [RadioStation]) -> [RadioStation] {
        var places: [String: Int] = [:], kept: [RadioStation] = []
        for station in stations {
            let folded = station.name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).filter { $0.isLetter || $0.isNumber }
            let key = station.country + "/" + (folded.isEmpty ? station.id : folded)
            guard let place = places[key] else {
                places[key] = kept.count
                kept.append(station)
                continue
            }
            let first = kept[place]
            let logos = first.logos + station.logos.filter { !first.logos.contains($0) }
            if first.stream.scheme == "http", station.stream.scheme == "https" { kept[place] = station }
            kept[place].logos = Array(logos.prefix(3))
        }
        return kept
    }
}

/// Une fiche, avec les noms de champs de l'annuaire.
struct RadioBrowserEntry: Decodable, Sendable {
    let stationuuid: String, name: String, url: String
    let url_resolved: String?, favicon: String?
    let countrycode: String, tags: String, codec: String
}

/// Les genres proposés, avec le mot que l'annuaire emploie.
enum RadioGenre: String, CaseIterable, Identifiable, Sendable {
    case news, talk, sport, hits = "pop", rock, rap, dance, electronic, chanson, jazz, classical, soul, reggae, metal, eighties = "80s", chill

    var id: String { rawValue }

    var title: LocalizedStringResource {
        switch self {
        case .news: LocalizedStringResource("radio.genre.news", defaultValue: "News", comment: "A kind of radio station.")
        case .talk: LocalizedStringResource("radio.genre.talk", defaultValue: "Talk", comment: "A kind of radio station.")
        case .sport: LocalizedStringResource("radio.genre.sport", defaultValue: "Sports", comment: "A kind of radio station.")
        case .hits: LocalizedStringResource("radio.genre.hits", defaultValue: "Pop", comment: "A kind of radio station.")
        case .rock: LocalizedStringResource("radio.genre.rock", defaultValue: "Rock", comment: "A kind of radio station.")
        case .rap: LocalizedStringResource("radio.genre.rap", defaultValue: "Rap", comment: "A kind of radio station.")
        case .dance: LocalizedStringResource("radio.genre.dance", defaultValue: "Dance", comment: "A kind of radio station.")
        case .electronic: LocalizedStringResource("radio.genre.electronic", defaultValue: "Electronic", comment: "A kind of radio station.")
        case .chanson: LocalizedStringResource("radio.genre.chanson", defaultValue: "Chanson", comment: "A kind of radio station: French songs.")
        case .jazz: LocalizedStringResource("radio.genre.jazz", defaultValue: "Jazz", comment: "A kind of radio station.")
        case .classical: LocalizedStringResource("radio.genre.classical", defaultValue: "Classical", comment: "A kind of radio station.")
        case .soul: LocalizedStringResource("radio.genre.soul", defaultValue: "Soul", comment: "A kind of radio station.")
        case .reggae: LocalizedStringResource("radio.genre.reggae", defaultValue: "Reggae", comment: "A kind of radio station.")
        case .metal: LocalizedStringResource("radio.genre.metal", defaultValue: "Metal", comment: "A kind of radio station.")
        case .eighties: LocalizedStringResource("radio.genre.eighties", defaultValue: "80s", comment: "A kind of radio station: music of the 1980s.")
        case .chill: LocalizedStringResource("radio.genre.chill", defaultValue: "Chill", comment: "A kind of radio station: calm music.")
        }
    }
}

/// L'annuaire libre Radio Browser. On ne lui envoie que le mot cherché, le pays et le genre.
struct RadioDirectory: Sendable {
    struct Query: Hashable, Sendable {
        var name = ""
        /// Vide : le monde entier.
        var country = ""
        var genre: RadioGenre?
    }

    static let pageSize = 100
    /// Le premier nom répond pour tous les serveurs en service ; les autres servent s'il ne répond pas.
    static let hosts = ["all.api.radio-browser.info", "de1.api.radio-browser.info", "fi1.api.radio-browser.info"]
    var load: @Sendable (URLRequest) async throws -> (Data, URLResponse) = { try await URLSession.shared.data(for: $0) }

    func stations(_ query: Query, page: Int = 0) async throws -> (stations: [RadioStation], hasMore: Bool) {
        var items = [URLQueryItem(name: "hidebroken", value: "true"), URLQueryItem(name: "order", value: "clickcount"), URLQueryItem(name: "reverse", value: "true"),
                     URLQueryItem(name: "limit", value: "\(Self.pageSize)"), URLQueryItem(name: "offset", value: "\(page * Self.pageSize)")]
        let name = query.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { items.append(URLQueryItem(name: "name", value: name)) }
        if !query.country.isEmpty { items.append(URLQueryItem(name: "countrycode", value: query.country)) }
        if let genre = query.genre { items.append(URLQueryItem(name: "tag", value: genre.rawValue)) }
        let entries: [RadioBrowserEntry] = try await get("stations/search", items)
        return (RadioStation.merged(entries.compactMap(RadioStation.init)), entries.count == Self.pageSize)
    }

    /// La même radio avec son adresse du moment.
    func current(_ station: RadioStation) async -> RadioStation? {
        let entries: [RadioBrowserEntry]? = try? await get("stations/byuuid", [URLQueryItem(name: "uuids", value: station.id)])
        return entries?.first.flatMap(RadioStation.init)
    }

    /// Les pays qui ont des radios, du plus fourni au moins fourni.
    func countries() async throws -> [String] {
        struct Country: Decodable { let name: String, stationcount: Int }
        let found: [Country] = try await get("countrycodes", [])
        return found.filter { $0.name.count == 2 }.sorted { $0.stationcount > $1.stationcount }.map { $0.name.uppercased() }
    }

    private func get<Answer: Decodable>(_ path: String, _ items: [URLQueryItem]) async throws -> Answer {
        var failure: any Error = URLError(.badServerResponse)
        for host in Self.hosts {
            try Task.checkCancellation()
            var address = URLComponents()
            address.scheme = "https"
            address.host = host
            address.path = "/json/" + path
            if !items.isEmpty { address.queryItems = items }
            // « + » veut dire « espace » dans une adresse : une radio comme « C+ » ne se trouverait pas.
            address.percentEncodedQuery = address.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            guard let url = address.url else { throw URLError(.badURL) }
            var request = URLRequest(url: url, timeoutInterval: 12)
            request.setValue(HTTPUserAgent.thirdParty, forHTTPHeaderField: "User-Agent")
            do {
                let (data, response) = try await load(request)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { continue }
                return try JSONDecoder().decode(Answer.self, from: data)
            } catch let error as URLError where error.code == .cancelled {
                throw CancellationError()
            } catch {
                failure = error
            }
        }
        throw failure
    }
}
