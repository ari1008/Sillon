import Foundation

/// Un livre audio vu comme une émission : le livre est le podcast, ses chapitres sont les épisodes.
///
/// Toute l'app (file, téléchargements, reprise, favoris, statistiques) marche ainsi avec les livres sans code en double.
/// L'adresse du « flux » dit d'où vient le livre ; `RSSService` passe par ici avant d'aller lire un vrai flux RSS.
enum BookFeed {
    /// Un livre ne change presque jamais : on ne redemande sa fiche qu'une fois par semaine.
    static let refreshInterval: TimeInterval = 7 * 24 * 3600

    static func isBook(_ feedURL: String) -> Bool {
        ArchiveBook.identifier(fromFeedURL: feedURL) != nil || LocalBook.id(fromFeedURL: feedURL) != nil
            || ExtensionAddress(feedURL)?.kind == .book
    }

    /// Vrai aussi pour les livres d'un rayon que l'on suit : on ne cache pas la moitié d'un livre parce qu'il a paru avant.
    static func keepsEveryChapter(_ feedURL: String) -> Bool { isBook(feedURL) || ExtensionAddress(feedURL) != nil }

    /// Les chapitres n'ont pas de date de parution. On leur en donne une par minute, dans l'ordre du livre : les listes,
    /// triées par date, restent dans l'ordre de lecture.
    static func date(forChapter index: Int) -> Date {
        Date(timeIntervalSince1970: 946_684_800 + Double(index) * 60)
    }

    /// Les réglages d'un livre que l'on ajoute : dans l'ordre, et aucun chapitre caché avec le temps.
    static func applyDefaults(to podcast: Podcast) {
        if isBook(podcast.url) { podcast.effectiveSettings.episodeSortOrder = .oldestFirst }
        podcast.effectiveSettings.autoHideUnplayedDays = 0
    }

    /// Le chapitre à lire après `guid`, ou nil à la fin du livre. Les chapitres déjà écoutés sont sautés.
    static func nextChapter(after guid: String, in episodes: [Episode]) -> Episode? {
        let ordered = episodes.sorted { ($0.feedItemIndex ?? .max) < ($1.feedItemIndex ?? .max) }
        guard let position = ordered.firstIndex(where: { $0.guid == guid }) else { return nil }
        return ordered[(position + 1)...].first { !$0.isPlayed && $0.audioUrl != nil }
    }
}
