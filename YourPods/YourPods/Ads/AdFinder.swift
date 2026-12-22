import Foundation

/// Celui qui lit un extrait numéroté et dit quelles phrases sont de la publicité.
protocol AdJudge: Sendable {
    func ads(in lines: [String]) async throws -> [AdFinding]
}

struct AdFinding: Codable, Equatable, Sendable {
    let first, last: Int
    let name: String?
}

/// Des mots minutés aux passages publicitaires.
enum AdFinder {
    static let window = 30, overlap = 5
    /// Un passage plus court est plus souvent une erreur qu'une pub.
    static let shortest: TimeInterval = 5
    /// Deux passages si proches sont le même bloc.
    static let gap: TimeInterval = 4

    /// Les mots en phrases, coupées aussi aux silences.
    static func sentences(from words: [TranscriptCue]) -> [TranscriptCue] {
        var sentences: [TranscriptCue] = [], text = "", start = 0.0, end = 0.0
        func close() {
            let sentence = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !sentence.isEmpty { sentences.append(TranscriptCue(text: sentence, start: start, duration: end - start)) }
            text = ""
        }
        for word in words {
            if !text.isEmpty, word.start - end > 1.2 { close() }
            if text.isEmpty { start = word.start; end = word.end }
            text += word.text
            end = max(end, word.end)
            if let last = text.last(where: { !$0.isWhitespace }), ".?!".contains(last), text.count > 25 { close() } else if text.count > 260 { close() }
        }
        close()
        return sentences
    }

    static func spans(in sentences: [TranscriptCue], judge: any AdJudge, progress: @Sendable (Double) -> Void = { _ in }) async throws -> [AdSpan] {
        var names: [Int: String] = [:]
        for start in stride(from: 0, to: sentences.count, by: window - overlap) {
            try Task.checkCancellation()
            let lines = sentences[start..<min(start + window, sentences.count)]
            for found in try await judge.ads(in: lines.map(\.text)) {
                let first = max(0, found.first), last = min(lines.count - 1, found.last)
                if first <= last { for line in first...last { names[start + line] = found.name ?? "" } }
            }
            progress(Double(min(start + window, sentences.count)) / Double(sentences.count))
            if start + window >= sentences.count { break }
        }
        return merged(names.sorted { $0.key < $1.key }.map { AdSpan(start: sentences[$0.key].start, end: sentences[$0.key].end, name: $0.value.isEmpty ? nil : $0.value) })
    }

    static func merged(_ spans: [AdSpan]) -> [AdSpan] {
        spans.sorted { $0.start < $1.start }.reduce(into: [AdSpan]()) { result, span in
            if let last = result.last, span.start - last.end <= gap {
                result[result.count - 1].end = max(last.end, span.end)
                if last.name == nil { result[result.count - 1].name = span.name }
            } else { result.append(span) }
        }.filter { $0.end - $0.start >= shortest }
    }
}
