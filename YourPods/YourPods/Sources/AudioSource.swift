import SwiftUI

/// Un endroit où chercher de quoi écouter. L'écran « Sources » les liste, et la recherche les interroge toutes ensemble.
enum AudioSource: String, CaseIterable, Identifiable, Sendable {
    case podcasts, librivox, litterature, files

    var id: String { rawValue }

    var title: LocalizedStringResource {
        switch self {
        case .podcasts:
            LocalizedStringResource("source.podcasts", defaultValue: "Podcasts",
                                    comment: "Name of the source that searches the podcast directory.")
        case .librivox:
            LocalizedStringResource("source.librivox", defaultValue: "LibriVox",
                                    comment: "Name of LibriVox, the library of free public-domain audiobooks. A proper noun: do not translate.")
        case .litterature:
            LocalizedStringResource("source.litterature", defaultValue: "Littérature audio",
                                    comment: "Name of Littérature audio.com, a French site of free audiobooks. A proper noun: do not translate.")
        case .files:
            LocalizedStringResource("source.files", defaultValue: "My Files",
                                    comment: "Name of the source that holds the audiobook files the user imported.")
        }
    }

    var summary: LocalizedStringResource {
        switch self {
        case .podcasts:
            LocalizedStringResource("source.podcasts.summary", defaultValue: "Every podcast in the directory",
                                    comment: "One line under the Podcasts source.")
        case .librivox:
            LocalizedStringResource("source.librivox.summary", defaultValue: "Free audiobooks, read by volunteers",
                                    comment: "One line under the LibriVox source.")
        case .litterature:
            LocalizedStringResource("source.litterature.summary", defaultValue: "French books, on the site itself",
                                    comment: "One line under the Littérature audio source, which opens the site itself.")
        case .files:
            LocalizedStringResource("source.files.summary", defaultValue: "Your own books: MP3, M4B, MP4…",
                                    comment: "One line under the My Files source.")
        }
    }

    var systemImage: String {
        switch self {
        case .podcasts: "dot.radiowaves.left.and.right"
        case .librivox: "books.vertical"
        case .litterature: "book"
        case .files: "folder"
        }
    }

    /// Faux pour un site que l'on ouvre soi-même : l'app ne l'interroge jamais.
    var isSearchable: Bool { self != .litterature }
}

/// Les sources que la recherche interroge. Toutes le sont au départ ; on garde la liste de celles que l'on a coupées, pour
/// qu'une source ajoutée par une mise à jour soit active d'office.
struct SourceSelection: RawRepresentable, Equatable, Sendable {
    static let storageKey = "sources.disabled"

    private(set) var disabled: Set<AudioSource>

    init(disabled: Set<AudioSource> = []) { self.disabled = disabled }

    init?(rawValue: String) {
        disabled = Set(rawValue.split(separator: ",").compactMap { AudioSource(rawValue: String($0)) })
    }

    var rawValue: String { disabled.map(\.rawValue).sorted().joined(separator: ",") }
    var enabled: [AudioSource] { AudioSource.allCases.filter { $0.isSearchable && !disabled.contains($0) } }

    subscript(source: AudioSource) -> Bool {
        get { !disabled.contains(source) }
        set { if newValue { disabled.remove(source) } else { disabled.insert(source) } }
    }
}

/// Ce qu'une source a répondu à une recherche. Une source en panne n'empêche pas de voir les autres.
struct SourceResults: Identifiable, Sendable {
    let source: AudioSource
    var results: [PodcastSearchResult] = []
    var error: String?
    var id: AudioSource { source }

    /// Interroge toutes les sources en même temps et rend les réponses dans l'ordre des sources.
    static func search(_ sources: [AudioSource],
                       using query: @escaping @Sendable (AudioSource) async throws -> [PodcastSearchResult]) async -> [SourceResults] {
        await withTaskGroup(of: SourceResults.self) { group in
            for source in sources {
                group.addTask {
                    do { return SourceResults(source: source, results: try await query(source)) }
                    catch { return SourceResults(source: source, error: error.localizedDescription) }
                }
            }
            var answers: [AudioSource: SourceResults] = [:]
            for await answer in group { answers[answer.source] = answer }
            return sources.compactMap { answers[$0] }
        }
    }
}

/// Un message prêt à être lu, à la place des résultats d'une source.
struct SourceMessage: LocalizedError {
    let errorDescription: String?
}
