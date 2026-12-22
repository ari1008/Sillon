import AVFoundation
import Foundation

/// Un livre fait avec des fichiers de l'utilisateur (MP3, M4A, M4B sans DRM), copiés dans le dossier de l'app.
///
/// Il a une adresse et des épisodes comme une émission, donc tout le reste de l'app le traite sans rien savoir. L'adresse est
/// sous `.invalid`, un nom que la norme réserve à ce qui n'existe pas : même par erreur, rien ne part sur le réseau.
struct LocalBook: Codable, Equatable, Sendable {
    struct Chapter: Codable, Equatable, Sendable {
        var file: String
        var title: String
        var seconds: Int?
    }

    static let host = "fichiers.sillon.invalid"
    static let guidPrefix = "fichier:"
    static let manifestName = "livre.json"
    static let coverName = "couverture"

    let id: String
    var title: String
    var author: String?
    var hasCover: Bool
    var addedAt: Date
    var chapters: [Chapter]

    // MARK: - Adresses

    var feedURL: String { Self.feedURL(for: id) }
    static func feedURL(for id: String) -> String { "https://\(host)/\(id)" }

    static func id(fromFeedURL feedURL: String) -> String? {
        guard let components = URLComponents(string: feedURL), components.host == host else { return nil }
        let path = components.path.split(separator: "/").map(String.init)
        guard path.count == 1, UUID(uuidString: path[0]) != nil else { return nil }
        return path[0]
    }

    func guid(of chapter: Chapter) -> String { "\(Self.guidPrefix)\(id)/\(chapter.file)" }

    // MARK: - Vu comme une émission

    func asFeed() -> (podcast: ParsedPodcast, episodes: [ParsedEpisode]) {
        var podcast = ParsedPodcast()
        podcast.title = title
        podcast.author = author
        podcast.logoUrl = hasCover ? "\(feedURL)/\(Self.coverName)" : nil
        podcast.showType = "serial"
        podcast.isComplete = true
        let episodes = chapters.enumerated().map { index, chapter in
            var episode = ParsedEpisode()
            episode.guid = guid(of: chapter)
            episode.title = chapter.title
            episode.audioUrl = "\(feedURL)/\(chapter.file)"
            episode.durationSeconds = chapter.seconds
            episode.pubDate = BookFeed.date(forChapter: index)
            episode.episodeNumber = Double(index + 1)
            episode.feedItemIndex = index
            return episode
        }
        return (podcast, episodes)
    }

    var asSearchResult: PodcastSearchResult {
        PodcastSearchResult(title: title, feedUrl: feedURL, artworkUrl: hasCover ? "\(feedURL)/\(Self.coverName)" : nil,
                            author: author, genre: nil, description: nil, websiteUrl: nil)
    }
}

/// Le dossier des livres de l'utilisateur. Un sous-dossier par livre : ses fichiers, sa couverture et sa fiche.
struct LocalBookStore: Sendable {
    static let shared = LocalBookStore(root: URL.applicationSupportDirectory.appendingPathComponent("Livres", isDirectory: true))
    /// Ce qu'on accepte d'essayer. C'est ensuite l'appareil qui dit s'il sait lire le fichier.
    static let audioExtensions: Set<String> = ["mp3", "m4a", "m4b", "aac", "wav", "flac", "mp4", "m4v", "mov", "aif", "aiff", "caf",
                                               "ac3", "ec3", "opus", "ogg", "oga"]

    enum ImportError: LocalizedError, Equatable {
        case noAudio, protected(String), unreadable(String)

        var errorDescription: String? {
            switch self {
            case .noAudio:
                String(localized: "files.error.noAudio", defaultValue: "There is no audio file here.",
                       comment: "Error after choosing files to import as an audiobook when none is an audio file.")
            case .protected(let name):
                String(localized: "files.error.protected", defaultValue: "“\(name)” is copy-protected and can’t be played here.",
                       comment: "Error after choosing an audiobook file with DRM. The argument is the file name.")
            case .unreadable(let name):
                String(localized: "files.error.unreadable", defaultValue: "“\(name)” can’t be read as audio.",
                       comment: "Error after choosing a file that holds no readable sound. The argument is the file name.")
            }
        }
    }

    let root: URL

    private func folder(_ id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }

    // MARK: - Lecture

    func book(id: String) -> LocalBook? {
        guard UUID(uuidString: id) != nil,
              let data = try? Data(contentsOf: folder(id).appendingPathComponent(LocalBook.manifestName)) else { return nil }
        return try? JSONDecoder().decode(LocalBook.self, from: data)
    }

    func books() -> [LocalBook] {
        let ids = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return ids.compactMap(book(id:)).sorted { $0.addedAt > $1.addedAt }
    }

    /// Les livres dont le titre ou l'auteur contient tous les mots cherchés, sans tenir compte des accents.
    func books(matching query: String) -> [LocalBook] {
        let words = query.split(whereSeparator: \.isWhitespace)
        return books().filter { book in
            words.allSatisfy { "\(book.title) \(book.author ?? "")".range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
    }

    /// Le fichier d'un chapitre, d'après l'identifiant de son épisode. Nil s'il manque ou si l'épisode vient d'ailleurs.
    func file(forGuid guid: String) -> URL? {
        guard guid.hasPrefix(LocalBook.guidPrefix) else { return nil }
        return existing(guid.dropFirst(LocalBook.guidPrefix.count))
    }

    /// Le fichier d'une adresse du livre : sa couverture ou un chapitre.
    func file(forAddress url: URL) -> URL? {
        guard url.host() == LocalBook.host else { return nil }
        return existing(url.path(percentEncoded: false).dropFirst())
    }

    private func existing(_ path: Substring) -> URL? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, UUID(uuidString: parts[0]) != nil, !parts[1].isEmpty, !parts[1].hasPrefix(".") else { return nil }
        let file = folder(parts[0]).appendingPathComponent(parts[1])
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }

    // MARK: - Import

    /// Copie les fichiers choisis et rend les livres ajoutés : un par fichier qui est un livre entier (M4B, ou fichier avec ses
    /// propres chapitres), et un seul pour tous les autres fichiers choisis ensemble. Un dossier compte pour les fichiers qu'il contient. Rien n'est gardé d'un livre qui échoue.
    func add(_ urls: [URL]) async throws -> [LocalBook] {
        let opened = urls.filter { $0.startAccessingSecurityScopedResource() }
        defer { opened.forEach { $0.stopAccessingSecurityScopedResource() } }

        let files = urls.flatMap(Self.audioFiles(at:))
        guard !files.isEmpty else { throw ImportError.noAudio }
        var whole: [URL] = [], parts: [URL] = []
        for file in files {
            if await Self.isWholeBook(file) { whole.append(file) } else { parts.append(file) }
        }

        var added: [LocalBook] = []
        do {
            for group in whole.map({ [$0] }) + (parts.isEmpty ? [] : [parts]) { added.append(try await add(group: group)) }
        } catch {
            added.forEach { remove(id: $0.id) }
            throw error
        }
        return added
    }

    func remove(id: String) {
        guard UUID(uuidString: id) != nil else { return }
        try? FileManager.default.removeItem(at: folder(id))
    }

    private static func isWholeBook(_ url: URL) async -> Bool {
        if url.pathExtension.lowercased() == "m4b" { return true }
        guard ["mp4", "m4a", "m4v", "mov"].contains(url.pathExtension.lowercased()) else { return false }
        return (try? await AVURLAsset(url: url).load(.availableChapterLocales))?.isEmpty == false
    }

    private static func audioFiles(at url: URL) -> [URL] {
        let isFolder = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        guard isFolder else { return audioExtensions.contains(url.pathExtension.lowercased()) ? [url] : [] }
        let found = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        return (found?.compactMap { $0 as? URL } ?? []).filter { audioExtensions.contains($0.pathExtension.lowercased()) }
    }

    private struct Track {
        let source: URL
        var title: String?
        var album: String?
        var author: String?
        var number: Int?
        var seconds: Int
        var cover: Data?
    }

    private func add(group: [URL]) async throws -> LocalBook {
        var tracks: [Track] = []
        for url in group { tracks.append(try await Self.read(url)) }
        tracks = Self.ordered(tracks)

        let id = UUID().uuidString
        let folder = folder(id)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            var chapters: [LocalBook.Chapter] = []
            for (index, track) in tracks.enumerated() {
                // Un nom simple et unique : deux dossiers peuvent avoir chacun leur « 01.mp3 ».
                let name = "\(index + 1).\(track.source.pathExtension.lowercased())"
                try FileManager.default.copyItem(at: track.source, to: folder.appendingPathComponent(name))
                let fallback = track.source.deletingPathExtension().lastPathComponent
                chapters.append(.init(file: name, title: track.title ?? fallback, seconds: track.seconds))
            }
            let cover = tracks.lazy.compactMap(\.cover).first
            try cover?.write(to: folder.appendingPathComponent(LocalBook.coverName))
            let book = LocalBook(id: id, title: Self.title(of: tracks), author: tracks.lazy.compactMap(\.author).first,
                                 hasCover: cover != nil, addedAt: Date(), chapters: chapters)
            try JSONEncoder().encode(book).write(to: folder.appendingPathComponent(LocalBook.manifestName), options: .atomic)
            return book
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    /// Par numéro de piste quand chaque fichier en a un différent, sinon par nom de fichier (« 2 » avant « 10 »).
    private static func ordered(_ tracks: [Track]) -> [Track] {
        let numbers = tracks.compactMap(\.number)
        if numbers.count == tracks.count, Set(numbers).count == numbers.count {
            return tracks.sorted { ($0.number ?? 0) < ($1.number ?? 0) }
        }
        return tracks.sorted { $0.source.path.localizedStandardCompare($1.source.path) == .orderedAscending }
    }

    private static func title(of tracks: [Track]) -> String {
        guard let first = tracks.first else { return "" }
        let name = first.source.deletingPathExtension().lastPathComponent
        if tracks.count == 1 { return first.album ?? first.title ?? name }
        return first.album ?? first.source.deletingLastPathComponent().lastPathComponent
    }

    private static func read(_ url: URL) async throws -> Track {
        let asset = AVURLAsset(url: url)
        let name = url.lastPathComponent
        guard let (duration, isProtected, isPlayable, metadata) = try? await asset.load(.duration, .hasProtectedContent, .isPlayable, .metadata)
        else { throw ImportError.unreadable(name) }
        guard !isProtected else { throw ImportError.protected(name) }
        let hasSound = (try? await asset.loadTracks(withMediaType: .audio))?.isEmpty == false
        guard isPlayable, hasSound, duration.seconds.isFinite, duration.seconds > 0 else { throw ImportError.unreadable(name) }

        func text(_ identifiers: AVMetadataIdentifier...) async -> String? {
            for identifier in identifiers {
                for item in AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: identifier) {
                    if let value = try? await item.load(.stringValue)?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty { return value }
                }
            }
            return nil
        }
        var cover: Data?
        if let art = AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: .commonIdentifierArtwork).first {
            cover = try? await art.load(.dataValue)
        }
        var number = await text(.id3MetadataTrackNumber).flatMap { $0.split(separator: "/").first.flatMap { Int($0) } }
        if number == nil, let item = AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: .iTunesMetadataTrackNumber).first,
           let data = try? await item.load(.dataValue), data.count >= 4 {
            // « trkn » : deux octets vides, puis le numéro sur deux octets.
            number = Int(data[data.startIndex + 2]) << 8 | Int(data[data.startIndex + 3])
        }
        return Track(source: url, title: await text(.commonIdentifierTitle), album: await text(.commonIdentifierAlbumName),
                     author: await text(.commonIdentifierArtist, .commonIdentifierAuthor, .iTunesMetadataAlbumArtist),
                     number: number.flatMap { $0 > 0 ? $0 : nil }, seconds: Int(duration.seconds.rounded()), cover: cover)
    }
}

/// Sert la couverture d'un livre à tout ce qui charge une image par `URLSession.shared`, sans rien demander au réseau.
final class LocalBookProtocol: URLProtocol {
    static func register() { URLProtocol.registerClass(LocalBookProtocol.self) }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == LocalBook.host }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let file = LocalBookStore.shared.file(forAddress: url),
              let data = try? Data(contentsOf: file, options: .mappedIfSafe),
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
