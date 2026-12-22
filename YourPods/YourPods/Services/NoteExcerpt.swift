import Foundation

/// Ce qui se disait autour d'un marque-page.
struct NoteExcerpt: Equatable, Sendable {
    let text: String
    let start, end: TimeInterval

    /// On pose un marque-page juste après avoir entendu quelque chose : l'extrait regarde surtout en arrière.
    static let before: TimeInterval = 25
    static let after: TimeInterval = 5

    static func window(around moment: TimeInterval, duration: TimeInterval?) -> ClosedRange<TimeInterval> {
        let start = max(0, moment - before)
        return start...max(start + 1, min(moment + after, duration.flatMap { $0 > 0 ? $0 : nil } ?? .infinity))
    }

    /// L'extrait pris dans une transcription déjà faite.
    init?(cues: [TranscriptCue], in window: ClosedRange<TimeInterval>) {
        let kept = cues.filter { $0.end > window.lowerBound && $0.start < window.upperBound }
        let text = kept.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: " ")
        guard !text.isEmpty, let first = kept.first, let last = kept.last else { return nil }
        self.text = text
        start = first.start
        end = last.end
    }

    /// Écoute les secondes autour du marque-page, sur l'appareil.
    static func listen(to audio: URL, in window: ClosedRange<TimeInterval>, duration: TimeInterval? = nil, session: URLSession = .shared, locale: Locale, engine: any MacSpeechTranscribing) async throws -> NoteExcerpt? {
        NoteExcerpt(cues: try await AudioPiece.hear(audio, in: window, duration: duration, session: session, locale: locale, engine: engine), in: window)
    }
}
