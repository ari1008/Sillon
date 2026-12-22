import Foundation
import Observation

/// Couper un texte minuté en lignes de sous-titres.
enum CaptionLines {
    static let longest = 84

    static func lines(from words: [TranscriptCue]) -> [TranscriptCue] {
        var lines: [TranscriptCue] = [], text = "", start = 0.0, end = 0.0
        func close() {
            let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !line.isEmpty { lines.append(TranscriptCue(text: line, start: start, duration: end - start)) }
            text = ""
        }
        for word in words {
            if !text.isEmpty, word.start - end > 1.2 || text.count + word.text.count > longest { close() }
            if text.isEmpty { start = word.start }
            text += word.text
            end = max(end, word.end)
            let last = text.last { !$0.isWhitespace }
            if let last, (".?!…".contains(last) && text.count > 25) || (",;:".contains(last) && text.count > 55) { close() }
        }
        close()
        return lines
    }

    /// Une transcription toute faite a parfois des paragraphes entiers : leurs mots se partagent leur durée.
    static func split(_ cues: [TranscriptCue]) -> [TranscriptCue] {
        cues.sorted { $0.start < $1.start }.flatMap { cue -> [TranscriptCue] in
            guard cue.text.count > longest else { return [cue] }
            let words = cue.text.split(whereSeparator: \.isWhitespace), letters = Double(words.reduce(0) { $0 + $1.count + 1 })
            var time = cue.start
            return lines(from: words.map { word in
                let length = cue.duration * Double(word.count + 1) / letters
                defer { time += length }
                return TranscriptCue(text: "\(word) ", start: time, duration: length)
            })
        }
    }

    /// Une transcription sans minutage ne peut pas suivre la voix.
    static func areTimed(_ cues: [TranscriptCue]) -> Bool {
        cues.count > 1 && Set(cues.map(\.start)).count > cues.count / 2
    }

    /// La ligne à montrer : elle reste un peu après la fin de la phrase, pour laisser le temps de lire.
    static func index(in lines: [TranscriptCue], at position: TimeInterval) -> Int? {
        var low = 0, high = lines.count
        while low < high {
            let middle = (low + high) / 2
            if lines[middle].start <= position { low = middle + 1 } else { high = middle }
        }
        return low > 0 && position < lines[low - 1].end + 3 ? low - 1 : nil
    }
}

/// Les sous-titres de l'épisode en cours. Sans transcription, l'appareil écoute l'épisode par morceaux, un peu en avance sur la voix.
@Observable @MainActor
final class LiveCaptions {
    typealias Hear = @Sendable (ClosedRange<TimeInterval>) async throws -> [TranscriptCue]

    enum Problem { case none, needsDownload, failed }

    /// Assez court pour que les premiers mots arrivent vite, et trois d'avance.
    nonisolated static let piece: TimeInterval = 30
    nonisolated static let ahead = 2
    /// Un mot coupé au bord d'un morceau est entendu en entier dans le suivant, qui reprend un peu avant pour avoir le début de la phrase.
    private static let before: TimeInterval = 6, after: TimeInterval = 2

    private(set) var lines: [TranscriptCue] = []
    private(set) var problem = Problem.none
    private(set) var isListening = false
    @ObservationIgnored private var heard: [Int: [TranscriptCue]] = [:]
    @ObservationIgnored private var failures: [Int: Int] = [:]

    /// Une transcription complète, de l'auteur ou déjà faite sur l'appareil.
    func show(_ cues: [TranscriptCue]) { lines = CaptionLines.split(cues) }

    func isHeard(_ position: TimeInterval) -> Bool { heard[Int(max(0, position) / Self.piece)] != nil }

    /// Le prochain morceau à écouter, ou rien quand l'avance suffit.
    func next(at position: TimeInterval, duration: TimeInterval) -> Int? {
        let now = Int(max(0, position) / Self.piece)
        return (now...now + Self.ahead).first { heard[$0] == nil && failures[$0, default: 0] < 3 && Double($0) * Self.piece < duration }
    }

    func listen(to piece: Int, duration: TimeInterval, hear: Hear) async {
        let start = Double(piece) * Self.piece, end = min(start + Self.piece, duration)
        isListening = true
        defer { isListening = false }
        do {
            let words = try await hear(max(0, start - Self.before)...min(end + Self.after, duration))
            try Task.checkCancellation()
            heard[piece] = words
            lines = CaptionLines.lines(from: Self.joined(heard))
            problem = .none
        } catch is AudioPiece.NeedsDownload {
            problem = .needsDownload
        } catch {
            guard !Task.isCancelled else { return }
            failures[piece, default: 0] += 1
            problem = .failed
        }
    }

    /// Les morceaux bout à bout. Deux écoutes du même passage ne minutent pas les mots pareil : le suivant reprend après les
    /// derniers mots du précédent, et sinon après la limite entre les deux.
    static func joined(_ heard: [Int: [TranscriptCue]]) -> [TranscriptCue] {
        func bare(_ cue: TranscriptCue) -> String { cue.text.lowercased().filter { $0.isLetter || $0.isNumber } }
        var words: [TranscriptCue] = []
        for (index, piece) in heard.sorted(by: { $0.key < $1.key }) {
            let start = Double(index) * Self.piece, end = start + Self.piece
            var first = piece.firstIndex { ($0.start + $0.end) / 2 >= start } ?? piece.count
            if heard[index - 1] != nil {
                for count in [3, 2] where words.count >= count {
                    let tail = words.suffix(count).map(bare), time = words[words.count - 1].start
                    let matches = piece.indices.dropLast(count - 1).filter { at in
                        piece[at..<at + count].map(bare) == tail && abs(piece[at + count - 1].start - time) < 4
                    }
                    if let match = matches.min(by: { abs(piece[$0 + count - 1].start - time) < abs(piece[$1 + count - 1].start - time) }) {
                        first = match + count
                        break
                    }
                }
            }
            words += piece[first...].prefix { ($0.start + $0.end) / 2 < end }
        }
        return words
    }

    /// Suit la lecture jusqu'à ce que l'écran se ferme ou que l'épisode change.
    func follow(position: () -> TimeInterval, duration: () -> TimeInterval, hear: Hear) async {
        while !Task.isCancelled {
            if problem == .needsDownload { return }
            if let piece = next(at: position(), duration: duration()) { await listen(to: piece, duration: duration(), hear: hear) }
            try? await Task.sleep(for: .seconds(problem == .failed ? 3 : 0.5))
        }
    }
}
