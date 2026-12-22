import Foundation

// Ce que les fichiers partagés avec l'app attendent d'elle.
struct TranscriptCue: Codable, Equatable, Sendable {
    let text: String
    let start, duration: TimeInterval
    var end: TimeInterval { start + duration }
}

struct TranscriptGenerationProgress: Sendable {
    enum Phase: Sendable { case installingLanguageAsset, preparingAnalyzer, transcribing }
    let phase: Phase
    var fractionCompleted: Double?
    var completedAudioSeconds: Double?
}
