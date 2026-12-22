import Foundation

/// Un livre de LibriVox, lu sur Internet Archive, qui héberge tous ses enregistrements.
///
/// L'API de LibriVox ne cherche qu'un début de titre exact et ignore la langue. Celle d'Internet Archive cherche dans les
/// titres et les auteurs, filtre par langue et donne la durée de chaque chapitre.
enum ArchiveBook {
    /// `https://archive.org/details/<identifiant>` : l'adresse publique du livre sert d'adresse de flux.
    static func feedURL(for identifier: String) -> String { "https://archive.org/details/\(identifier)" }

    static func identifier(fromFeedURL feedURL: String) -> String? {
        guard let components = URLComponents(string: feedURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              components.scheme == "https" || components.scheme == "http",
              let host = components.host?.lowercased(), host == "archive.org" || host == "www.archive.org" else { return nil }
        let path = components.path.split(separator: "/").map(String.init)
        guard path.count == 2, path[0] == "details", isValidIdentifier(path[1]) else { return nil }
        return path[1]
    }

    /// Les identifiants d'Internet Archive : lettres sans accent, chiffres, point, tiret, souligné.
    static func isValidIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || [45, 46, 95].contains(byte)
        }
    }

    static func metadataURL(for identifier: String) -> URL? { URL(string: "https://archive.org/metadata/\(identifier)") }
    static func coverURL(for identifier: String) -> String { "https://archive.org/services/img/\(identifier)" }

    static func fetch(identifier: String, session: URLSession) async throws -> (podcast: ParsedPodcast, episodes: [ParsedEpisode]) {
        guard let url = metadataURL(for: identifier) else { throw RSSError.invalidURL }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.applyYourPodsUserAgent()
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw RSSError.httpError(http.statusCode)
        }
        return try parse(data, identifier: identifier)
    }

    // MARK: - Lecture de la fiche

    static func parse(_ data: Data, identifier: String) throws -> (podcast: ParsedPodcast, episodes: [ParsedEpisode]) {
        let item = try JSONDecoder().decode(Item.self, from: data)
        let chapters = chapters(in: item.files ?? [])
        guard let metadata = item.metadata, !chapters.isEmpty else { throw RSSError.emptyFeed }

        var podcast = ParsedPodcast()
        podcast.title = metadata.title?.first ?? identifier
        podcast.author = metadata.creator?.text
        podcast.description = metadata.description?.text
        podcast.logoUrl = cover(in: item.files ?? [], identifier: identifier) ?? coverURL(for: identifier)
        podcast.website = feedURL(for: identifier)
        podcast.language = metadata.language?.first
        podcast.showType = "serial"
        podcast.isComplete = true

        let episodes = chapters.enumerated().map { index, file in
            var episode = ParsedEpisode()
            episode.guid = "archive:\(identifier)/\(file.original ?? file.name)"
            episode.title = file.title?.text.strippingHTML() ?? "\(podcast.title) \(index + 1)"
            episode.audioUrl = downloadURL(identifier: identifier, file: file.name)
            episode.durationSeconds = file.length.flatMap { seconds(from: $0.text) }
            episode.pubDate = BookFeed.date(forChapter: index)
            episode.episodeNumber = Double(index + 1)
            episode.feedItemIndex = index
            return episode
        }
        return (podcast, episodes)
    }

    /// Un fichier par chapitre. Chaque chapitre existe souvent en 128 et en 64 kbit/s : on prend le 128, qui est l'original,
    /// et le 64 seulement quand il est seul.
    private static func chapters(in files: [File]) -> [File] {
        let audio = files.filter { $0.name.lowercased().hasSuffix(".mp3") }
        var best: [String: File] = [:]
        for file in audio {
            let key = file.original.flatMap { $0.lowercased().hasSuffix(".mp3") ? $0 : nil } ?? file.name
            if let held = best[key], rank(held) <= rank(file) { continue }
            best[key] = file
        }
        return best.values.sorted { first, second in
            let a = first.track.flatMap { number($0.text) }, b = second.track.flatMap { number($0.text) }
            if let a, let b, a != b { return a < b }
            return (first.original ?? first.name).localizedStandardCompare(second.original ?? second.name) == .orderedAscending
        }
    }

    private static func rank(_ file: File) -> Int {
        let format = file.format?.lowercased() ?? ""
        if format.contains("128") { return 0 }
        if file.source == "original" { return 1 }
        if format.contains("vbr") { return 2 }
        return 3
    }

    private static func cover(in files: [File], identifier: String) -> String? {
        let images = files.filter { $0.format == "JPEG" && !$0.name.hasPrefix("__") }
        return images.max { (Int($0.size?.text ?? "") ?? 0) < (Int($1.size?.text ?? "") ?? 0) }
            .flatMap { downloadURL(identifier: identifier, file: $0.name) }
    }

    static func downloadURL(identifier: String, file: String) -> String? {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "?#;+&")
        return file.addingPercentEncoding(withAllowedCharacters: allowed)
            .map { "https://archive.org/download/\(identifier)/\($0)" }
    }

    /// « 495.23 », « 08:15 » ou « 1:02:03 ».
    static func seconds(from text: String) -> Int? {
        let parts = text.split(separator: ":").map { Double($0) }
        guard !parts.isEmpty, parts.count <= 3, !parts.contains(nil) else { return nil }
        let total = parts.compactMap { $0 }.reduce(0) { $0 * 60 + $1 }
        guard total.isFinite, total > 0, total < 1_000_000 else { return nil }
        return Int(total.rounded())
    }

    /// « 3/70 » ou « 3 ».
    private static func number(_ track: String) -> Int? {
        track.split(separator: "/").first.flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    }

    // MARK: - Format JSON

    /// Internet Archive écrit un même champ tantôt en texte, tantôt en nombre, tantôt en liste.
    struct Flexible: Decodable {
        let values: [String]
        var first: String? { values.first }
        var text: String { values.joined(separator: ", ") }

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let list = try? container.decode([String].self) { values = list }
            else if let text = try? container.decode(String.self) { values = [text] }
            else if let number = try? container.decode(Double.self) { values = [String(number)] }
            else { values = [] }
        }
    }

    private struct Item: Decodable {
        let metadata: Metadata?
        let files: [File]?
    }

    private struct Metadata: Decodable {
        let title, creator, description, language: Flexible?
    }

    private struct File: Decodable {
        let name: String
        let source, format, original: String?
        let title, track, length, size: Flexible?
    }
}
