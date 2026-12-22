import Foundation

/// Un passage gardé, tel que le widget l'affiche. L'app l'écrit, le widget le lit.
struct KeptPassage: Codable, Equatable, Identifiable, Sendable {
    let id: String
    /// Ce qui se dit, ou la note quand le passage n'a pas de texte.
    let text: String
    let episode: String
    let podcast: String
    let start: Double

    /// Le début du passage : 3:49, ou 1:02:03.
    var moment: String {
        let total = start.isFinite ? max(0, Int(start)) : 0
        let tail = String(format: "%02d", total % 60)
        return total < 3600 ? "\(total / 60):\(tail)" : "\(total / 3600):\(String(format: "%02d", total / 60 % 60)):\(tail)"
    }

    /// Ouvre l'app et lit le passage.
    var url: URL? {
        var link = URLComponents()
        link.scheme = "yourpods"
        link.host = "passage"
        link.queryItems = [URLQueryItem(name: "id", value: id)]
        return link.url
    }

    static func id(in url: URL) -> String? {
        guard url.scheme == "yourpods", url.host() == "passage" else { return nil }
        return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "id" }?.value
    }
}

enum KeptPassages {
    static let widgetKind = "SillonPassages"
    static let limit = 20
    private static let key = "keptPassages"
    static var shared: UserDefaults? { UserDefaults(suiteName: "group.com.ari1008.sillon") }

    static func read(from defaults: UserDefaults? = shared) -> [KeptPassage] {
        defaults?.data(forKey: key).flatMap { try? JSONDecoder().decode([KeptPassage].self, from: $0) } ?? []
    }

    /// Vrai si la liste a changé.
    @discardableResult
    static func write(_ passages: [KeptPassage], to defaults: UserDefaults? = shared) -> Bool {
        let passages = Array(passages.prefix(limit))
        guard let defaults, read(from: defaults) != passages, let data = try? JSONEncoder().encode(passages) else { return false }
        defaults.set(data, forKey: key)
        return true
    }

    /// Les passages à montrer à cette heure : les plus récents, ou un différent toutes les trois heures dans un petit widget.
    static func shown(_ passages: [KeptPassage], count: Int, at date: Date) -> [KeptPassage] {
        guard count == 1, !passages.isEmpty else { return Array(passages.prefix(count)) }
        return [passages[Int(date.timeIntervalSince1970 / turn) % passages.count]]
    }

    static let turn: TimeInterval = 3 * 3600
}
