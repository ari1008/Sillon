import AVFoundation
import Foundation
import Synchronization

/// Quelques secondes d'un épisode, téléchargé ou en ligne, à faire écouter à la reconnaissance vocale.
enum AudioPiece {
    /// Ce son en ligne n'a pas un débit régulier : on ne sait pas où sont ses secondes sans l'avoir en entier.
    struct NeedsDownload: Error {}

    /// Un son en ligne ne se découpe pas ; d'un MP3, on peut ne prendre que les octets de ces secondes.
    static func canCut(to audio: URL, duration: TimeInterval?) -> Bool {
        audio.isFileURL || (audio.pathExtension.lowercased() == "mp3" && (duration ?? 0) > 0)
    }

    /// Les octets de ces secondes, dans un fichier au débit régulier. Un MP3 se lit à partir de n'importe où.
    static func bytes(of window: ClosedRange<TimeInterval>, duration: TimeInterval, size: Int, header: Int = 0) -> ClosedRange<Int> {
        let perSecond = Double(max(0, size - header)) / duration
        let first = min(header + max(0, Int(window.lowerBound * perSecond)), max(0, size - 1))
        return first...max(first, min(size - 1, header + Int(window.upperBound * perSecond)))
    }

    /// La place du titre et de la pochette au début d'un MP3 (ID3v2), qui ne sont pas du son.
    static func headerSize(_ start: Data) -> Int {
        let start = [UInt8](start)
        guard start.count >= 10, start.starts(with: Array("ID3".utf8)) else { return 0 }
        return 10 + start[6...9].reduce(0) { $0 << 7 | Int($1 & 0x7F) }
    }

    /// Au débit variable, la première trame le dit : on ne sait pas à quels octets sont ces secondes.
    static func isVariable(_ frame: Data) -> Bool { frame.range(of: Data("Xing".utf8)) != nil || frame.range(of: Data("VBRI".utf8)) != nil }

    /// Ce qui se dit pendant ces secondes, compté depuis le début de l'épisode.
    static func hear(_ audio: URL, in window: ClosedRange<TimeInterval>, duration: TimeInterval?, session: URLSession = .shared,
                     locale: Locale, engine: any MacSpeechTranscribing) async throws -> [TranscriptCue] {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("extrait-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let piece = folder.appendingPathComponent(audio.isFileURL ? "extrait.m4a" : "extrait.mp3")
        if audio.isFileURL {
            try await cut(audio, window, to: piece)
        } else if canCut(to: audio, duration: duration), let duration {
            try await fetch(window, of: audio, duration: duration, to: piece, session: session)
        } else { throw NeedsDownload() }
        return try await engine.transcribe(audioFileURL: piece, locale: locale) { _ in }
            .map { TranscriptCue(text: $0.text, start: $0.start + window.lowerBound, duration: $0.duration) }
    }

    /// Demandé une seule fois par son.
    private struct Layout { let size, header: Int }
    private static let layouts = Mutex<[URL: Layout]>([:])

    private static func fetch(_ window: ClosedRange<TimeInterval>, of audio: URL, duration: TimeInterval, to file: URL, session: URLSession) async throws {
        func request(_ range: ClosedRange<Int>) -> URLRequest {
            var request = URLRequest(url: audio, timeoutInterval: 30)
            request.applyYourPodsUserAgent()
            request.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
            return request
        }
        func load(_ range: ClosedRange<Int>) async throws -> Data {
            let (data, answer) = try await session.data(for: request(range))
            guard (answer as? HTTPURLResponse)?.statusCode == 206 else { throw NeedsDownload() }
            return data
        }
        let layout: Layout
        if let known = layouts.withLock({ $0[audio] }) { layout = known } else {
            // Un serveur qui ignore la demande enverrait tout l'épisode : on regarde sa réponse avant de lire.
            let (stream, response) = try await session.bytes(for: request(0...9))
            guard let http = response as? HTTPURLResponse, http.statusCode == 206,
                  let size = http.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap({ Int($0) }), size > 0 else { throw NeedsDownload() }
            var start = Data()
            for try await byte in stream { start.append(byte) }
            let header = min(headerSize(start), size - 1)
            guard try await !isVariable(load(header...min(size - 1, header + 400))) else { throw NeedsDownload() }
            layout = Layout(size: size, header: header)
            layouts.withLock { $0[audio] = layout }
        }
        let range = bytes(of: window, duration: duration, size: layout.size, header: layout.header)
        guard range.count < 20_000_000 else { throw NeedsDownload() }
        let data = try await load(range)
        try data.write(to: file)
        // Ces octets durent plus ou moins que prévu : le débit change sans le dire, et le texte tomberait à côté.
        let sound = try AVAudioFile(forReading: file)
        let expected = min(window.upperBound, duration) - window.lowerBound
        guard abs(Double(sound.length) / sound.fileFormat.sampleRate - expected) <= max(1.5, expected * 0.1) else { throw NeedsDownload() }
    }

    private static func cut(_ audio: URL, _ window: ClosedRange<TimeInterval>, to piece: URL) async throws {
        guard let export = AVAssetExportSession(asset: AVURLAsset(url: audio), presetName: AVAssetExportPresetAppleM4A) else { throw MacSpeechError.invalidInput }
        export.timeRange = CMTimeRange(start: CMTime(seconds: window.lowerBound, preferredTimescale: 600),
                                       end: CMTime(seconds: window.upperBound, preferredTimescale: 600))
        try await export.export(to: piece, as: .m4a)
    }
}
