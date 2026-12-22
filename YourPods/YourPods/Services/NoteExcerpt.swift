import AVFoundation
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

    /// Un son en ligne ne se découpe pas ; d'un MP3, on peut ne prendre que les octets de ces secondes.
    static func canListen(to audio: URL, duration: TimeInterval?) -> Bool {
        audio.isFileURL || (audio.pathExtension.lowercased() == "mp3" && (duration ?? 0) > 0)
    }

    /// Les octets de ces secondes, dans un fichier au débit régulier. Un MP3 se lit à partir de n'importe où.
    static func bytes(of window: ClosedRange<TimeInterval>, duration: TimeInterval, size: Int) -> ClosedRange<Int> {
        let perSecond = Double(size) / duration
        let first = min(max(0, Int(window.lowerBound * perSecond)), max(0, size - 1))
        return first...max(first, min(size - 1, Int(window.upperBound * perSecond)))
    }

    private static func fetch(_ window: ClosedRange<TimeInterval>, of audio: URL, duration: TimeInterval, to file: URL, session: URLSession) async throws {
        func ask(_ range: ClosedRange<Int>) async throws -> (Data, HTTPURLResponse) {
            var request = URLRequest(url: audio, timeoutInterval: 30)
            request.applyYourPodsUserAgent()
            request.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
            let (bytes, response) = try await session.bytes(for: request)
            // Un serveur qui ignore la demande enverrait tout l'épisode : on s'arrête avant.
            guard let http = response as? HTTPURLResponse, http.statusCode == 206 else { throw URLError(.badServerResponse) }
            var data = Data()
            for try await byte in bytes { data.append(byte) }
            return (data, http)
        }
        let (_, head) = try await ask(0...1)
        guard let size = head.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap({ Int($0) }), size > 0 else { throw URLError(.badServerResponse) }
        let range = bytes(of: window, duration: duration, size: size)
        guard range.count < 20_000_000 else { throw URLError(.dataLengthExceedsMaximum) }
        try await ask(range).0.write(to: file)
    }

    /// Écoute les secondes autour du marque-page, sur l'appareil.
    static func listen(to audio: URL, in window: ClosedRange<TimeInterval>, duration: TimeInterval? = nil, session: URLSession = .shared, locale: Locale, engine: any MacSpeechTranscribing) async throws -> NoteExcerpt? {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("extrait-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let piece = folder.appendingPathComponent(audio.isFileURL ? "extrait.m4a" : "extrait.mp3")
        if audio.isFileURL {
            try await cut(audio, window, to: piece)
        } else if canListen(to: audio, duration: duration), let duration {
            try await fetch(window, of: audio, duration: duration, to: piece, session: session)
        } else { throw MacSpeechError.invalidInput }
        let cues = try await engine.transcribe(audioFileURL: piece, locale: locale) { _ in }
        return NoteExcerpt(cues: cues.map { TranscriptCue(text: $0.text, start: $0.start + window.lowerBound, duration: $0.duration) }, in: window)
    }

    private static func cut(_ audio: URL, _ window: ClosedRange<TimeInterval>, to piece: URL) async throws {
        guard let export = AVAssetExportSession(asset: AVURLAsset(url: audio), presetName: AVAssetExportPresetAppleM4A) else { throw MacSpeechError.invalidInput }
        export.timeRange = CMTimeRange(start: CMTime(seconds: window.lowerBound, preferredTimescale: 600),
                                       end: CMTime(seconds: window.upperBound, preferredTimescale: 600))
        try await export.export(to: piece, as: .m4a)
    }
}
