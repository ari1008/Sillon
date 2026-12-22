import Foundation

/// Reprise intelligente : après une pause, la lecture repart un peu plus tôt, d'autant plus que la pause a été longue.
///
/// On note l'instant où chaque épisode s'est arrêté. Sans cette note (première écoute, position venue d'un autre appareil),
/// la lecture reprend exactement où elle en était.
struct ResumeRewind {
    static let enabledKey = "smartResumeEnabled"
    static let storageKey = "smartResume.stoppedAt"
    private static let maximumEpisodes = 200

    var defaults: UserDefaults = .standard

    var isEnabled: Bool { defaults.object(forKey: Self.enabledKey) as? Bool ?? true }

    static func seconds(afterPauseOf pause: TimeInterval) -> TimeInterval {
        switch pause {
        case ..<60: 0
        case ..<600: 3
        case ..<3600: 10
        case ..<86_400: 20
        default: 30
        }
    }

    func noteStop(of episode: String, at date: Date = .now) {
        var stops = defaults.dictionary(forKey: Self.storageKey) as? [String: Double] ?? [:]
        stops[episode] = date.timeIntervalSince1970
        if stops.count > Self.maximumEpisodes, let oldest = stops.min(by: { $0.value < $1.value }) { stops[oldest.key] = nil }
        defaults.set(stops, forKey: Self.storageKey)
    }

    /// Un épisode quitté sans pause n'a pas encore de note ; celui que l'on avait mis en pause garde la sienne.
    func noteStopIfPlaying(_ episode: String, at date: Date = .now) {
        if defaults.dictionary(forKey: Self.storageKey)?[episode] == nil { noteStop(of: episode, at: date) }
    }

    /// La position d'où repartir. La note est consommée : appuyer deux fois sur lecture ne recule pas deux fois.
    func position(resuming episode: String, at position: TimeInterval, now: Date = .now) -> TimeInterval {
        var stops = defaults.dictionary(forKey: Self.storageKey) as? [String: Double] ?? [:]
        guard let stopped = stops.removeValue(forKey: episode) else { return position }
        defaults.set(stops, forKey: Self.storageKey)
        guard isEnabled, position > 0 else { return position }
        return max(0, position - Self.seconds(afterPauseOf: now.timeIntervalSince1970 - stopped))
    }
}
