import AVFoundation
import Foundation
import OSLog
import Speech
import Synchronization

protocol MacSpeechTranscribing: Sendable {
    /// Transcribe a local audio URL whose download provenance was already verified.
    func transcribe(audioFileURL: URL, locale: Locale,
                    progress: @escaping @Sendable (TranscriptGenerationProgress) -> Void) async throws -> [TranscriptCue]
    /// Whether the inventory says the model is installed; true also means the status is unknown.
    func languageModelInstalled(for locale: Locale) async -> Bool
}

extension MacSpeechTranscribing {
    func languageModelInstalled(for locale: Locale) async -> Bool { true }
}

struct SpeechResultSnapshot: Sendable {
    let isFinal: Bool
    let text: String
    let start: Double
    let duration: Double
}

enum SpeechResultMapper {
    /// Les mots d'une phrase, avec leur moment. Un bout de mot arrive parfois sans le sien : il se colle au mot d'avant.
    static func words(_ runs: [(text: String, time: ClosedRange<Double>?)], in phrase: SpeechResultSnapshot) -> [SpeechResultSnapshot] {
        var words: [SpeechResultSnapshot] = []
        for run in runs {
            let isNew = words.isEmpty || run.text.first?.isWhitespace == true
            if isNew {
                let start = run.time?.lowerBound ?? words.last.map { $0.start + $0.duration } ?? phrase.start
                words.append(SpeechResultSnapshot(isFinal: true, text: run.text, start: start, duration: max(0.01, (run.time?.upperBound ?? start) - start)))
            } else if let last = words.popLast() {
                let end = max(last.start + last.duration, run.time?.upperBound ?? 0)
                words.append(SpeechResultSnapshot(isFinal: true, text: last.text + run.text, start: last.start, duration: end - last.start))
            }
        }
        return words
    }

    /// Convert valid final results into timed transcript cues.
    static func cues(from results: [SpeechResultSnapshot]) -> [TranscriptCue] {
        results.compactMap { result in
            guard result.isFinal, !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  result.start.isFinite, result.start >= 0, result.duration.isFinite, result.duration > 0,
                  (result.start + result.duration).isFinite else { return nil }
            return TranscriptCue(text: result.text, start: result.start, duration: result.duration)
        }
    }
}

enum MacSpeechError: Error, Equatable {
    case speechUnavailable
    case assetsUnavailable
    case invalidInput
    case conversionFailed
}

/// One attempt owns one session; tests substitute only in-memory boundaries.
protocol MacSpeechSession: Sendable {
    func isAvailable() async throws -> Bool
    func assetsInstalled() async throws -> Bool
    func installAssets(progress: @escaping @Sendable (TranscriptGenerationProgress) -> Void) async throws
    func naturalFormat(for url: URL) async throws -> AVAudioFormat
    func bestFormat(considering natural: AVAudioFormat) async throws -> AVAudioFormat?
    func prepare(format: AVAudioFormat, progress: @escaping @Sendable (TranscriptGenerationProgress) -> Void) async throws
    func startCollectingResults(progress: @escaping @Sendable (TranscriptGenerationProgress) -> Void) async
    func analyze(url: URL, format: AVAudioFormat) async throws -> CMTime?
    func finalize(through time: CMTime) async throws
    func finishCollectingResults() async throws -> [SpeechResultSnapshot]
    func cancel() async
}

enum MacSpeechPreparation {
    /// Install assets, negotiate using the source format and prepare the selected format.
    static func prepare(session: any MacSpeechSession, url: URL,
                        progress: @escaping @Sendable (TranscriptGenerationProgress) -> Void) async throws -> AVAudioFormat {
        try Task.checkCancellation()
        guard try await session.isAvailable() else { throw MacSpeechError.speechUnavailable }
        try Task.checkCancellation()
        if try await !session.assetsInstalled() {
            try Task.checkCancellation()
            try await session.installAssets(progress: progress)
        }
        try Task.checkCancellation()
        let natural = try await session.naturalFormat(for: url)
        try Task.checkCancellation()
        var selected = try await session.bestFormat(considering: natural)
        if selected == nil {
            // A missing format can mean additional assets, even after an installed verdict.
            try Task.checkCancellation()
            _ = try await session.assetsInstalled()
            try Task.checkCancellation()
            try await session.installAssets(progress: progress)
            try Task.checkCancellation()
            selected = try await session.bestFormat(considering: natural)
        }
        guard let selected else { throw MacSpeechError.assetsUnavailable }
        try Task.checkCancellation()
        try await session.prepare(format: selected, progress: progress)
        try Task.checkCancellation()
        return selected
    }
}

@available(iOS 26, macOS 26, *)
struct SpeechAnalyzerTranscriptEngine: MacSpeechTranscribing {
    typealias SessionFactory = @Sendable (Locale) async throws -> any MacSpeechSession
    private static let logger = Logger(subsystem: "com.yourpods", category: "transcription")
    private let makeSession: SessionFactory

    /// Inject a fresh session factory for each transcription attempt.
    init(makeSession: @escaping SessionFactory = { locale in LiveMacSpeechSession(locale: locale) }) {
        self.makeSession = makeSession
    }

    /// Un repère par mot au lieu d'un par phrase, pour les sous-titres.
    static var wordByWord: Self { Self { LiveMacSpeechSession(locale: $0, wordByWord: true) } }

    func languageModelInstalled(for locale: Locale) async -> Bool {
        guard let session = try? await makeSession(locale) else {
            Self.logger.debug("Speech model status unavailable: could not create a session")
            return true
        }
        let installed = try? await session.assetsInstalled()
        await session.cancel()
        if installed == nil { Self.logger.debug("Speech model status unavailable: inventory check failed") }
        return installed ?? true
    }

    /// Transcribe a verified local file and return only a completed attempt's final cues.
    func transcribe(audioFileURL: URL, locale: Locale,
                    progress: @escaping @Sendable (TranscriptGenerationProgress) -> Void) async throws -> [TranscriptCue] {
        try Task.checkCancellation()
        guard audioFileURL.isFileURL else { throw MacSpeechError.invalidInput }
        let session = try await makeSession(locale)
        return try await withTaskCancellationHandler {
            do {
                let format = try await MacSpeechPreparation.prepare(session: session, url: audioFileURL, progress: progress)
                await session.startCollectingResults(progress: progress)
                try Task.checkCancellation()
                guard let lastSample = try await session.analyze(url: audioFileURL, format: format) else {
                    await session.cancel()
                    try Task.checkCancellation()
                    return []
                }
                try Task.checkCancellation()
                try await session.finalize(through: lastSample)
                try Task.checkCancellation()
                let results = try await session.finishCollectingResults()
                try Task.checkCancellation()
                return SpeechResultMapper.cues(from: results)
            } catch {
                await session.cancel()
                if Task.isCancelled { throw CancellationError() }
                throw error
            }
        } onCancel: {
            // Cancellation must unblock framework preparation/analysis, not just the next await.
            Task { await session.cancel() }
        }
    }
}

/// Ce qui transcrit sur cet appareil : le modèle récent, ou celui de la dictée quand le matériel ne permet pas le premier.
@available(iOS 26, macOS 26, *)
enum SpeechListener {
    case speech(SpeechTranscriber)
    case dictation(DictationTranscriber)

    init(locale: Locale) {
        self = SpeechTranscriber.isAvailable
            ? .speech(SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange]))
            : .dictation(DictationTranscriber(locale: locale, contentHints: [], transcriptionOptions: [.punctuation], reportingOptions: [], attributeOptions: [.audioTimeRange]))
    }

    var module: any SpeechModule {
        switch self {
        case .speech(let transcriber): transcriber
        case .dictation(let transcriber): transcriber
        }
    }

    /// La langue à écouter, ou rien si cet appareil ne sait pas l'écrire.
    static func locale(for language: String?) async -> Locale? {
        let supported = SpeechTranscriber.isAvailable ? await SpeechTranscriber.supportedLocales : await DictationTranscriber.supportedLocales
        return MacSpeechLocalePolicy.locale(feedLanguage: language ?? Locale.current.identifier, supported: supported)
    }

    func forEachFinal(_ body: (AttributedString, CMTimeRange) throws -> Void) async throws {
        switch self {
        case .speech(let transcriber): for try await result in transcriber.results where result.isFinal { try body(result.text, result.range) }
        case .dictation(let transcriber): for try await result in transcriber.results where result.isFinal { try body(result.text, result.range) }
        }
    }
}

@available(iOS 26, macOS 26, *)
private actor LiveMacSpeechSession: MacSpeechSession {
    private let listener: SpeechListener
    private let analyzer: SpeechAnalyzer
    private let installationProgress = SpeechProgressObservation()
    private let preparationProgress = SpeechProgressObservation()
    private var collector: Task<[SpeechResultSnapshot], any Error>?
    private var collectionFailure: (any Error)?
    private var audioDuration: Double?
    private var cancelled = false
    private let wordByWord: Bool

    init(locale: Locale, wordByWord: Bool = false) {
        self.wordByWord = wordByWord
        listener = SpeechListener(locale: locale)
        analyzer = SpeechAnalyzer(modules: [listener.module], options: .init(priority: .background, modelRetention: .whileInUse))
    }

    func isAvailable() async throws -> Bool { true }

    func assetsInstalled() async throws -> Bool {
        try Task.checkCancellation()
        return await AssetInventory.status(forModules: [listener.module]) == .installed
    }

    func installAssets(progress: @escaping @Sendable (TranscriptGenerationProgress) -> Void) async throws {
        try Task.checkCancellation()
        guard let request = try await AssetInventory.assetInstallationRequest(supporting: [listener.module]) else { return }
        installationProgress.observe(request.progress, phase: .installingLanguageAsset, progress: progress)
        defer { installationProgress.stopObserving() }
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await request.downloadAndInstall()
            try Task.checkCancellation()
        } onCancel: {
            request.progress.cancel()
        }
    }

    func naturalFormat(for url: URL) async throws -> AVAudioFormat {
        try Task.checkCancellation()
        guard url.isFileURL else { throw MacSpeechError.invalidInput }
        // This actor opens the verified file off the main actor; only metadata escapes.
        let file = try AVAudioFile(forReading: url)
        let rate = file.processingFormat.sampleRate
        audioDuration = rate > 0 ? Double(file.length) / rate : nil
        return file.processingFormat
    }

    func bestFormat(considering natural: AVAudioFormat) async throws -> AVAudioFormat? {
        try Task.checkCancellation()
        return await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [listener.module], considering: natural)
    }

    func prepare(format: AVAudioFormat, progress: @escaping @Sendable (TranscriptGenerationProgress) -> Void) async throws {
        try Task.checkCancellation()
        let observation = preparationProgress
        defer { observation.stopObserving() }
        progress(.init(phase: .preparingAnalyzer))
        try await analyzer.prepareToAnalyze(in: format, withProgressReadyHandler: { frameworkProgress in
            observation.observe(frameworkProgress, phase: .preparingAnalyzer, progress: progress)
        })
        try Task.checkCancellation()
    }

    func startCollectingResults(progress: @escaping @Sendable (TranscriptGenerationProgress) -> Void) async {
        guard !cancelled else { return }
        let listener = listener
        let duration = audioDuration, wordByWord = wordByWord
        collector = Task {
            var finalResults: [SpeechResultSnapshot] = []
            do {
                try await listener.forEachFinal { text, range in
                    try Task.checkCancellation()
                    let snapshot = SpeechResultSnapshot(isFinal: true, text: String(text.characters),
                                                        start: range.start.seconds, duration: range.duration.seconds)
                    guard let cue = SpeechResultMapper.cues(from: [snapshot]).first else { return }
                    if wordByWord {
                        finalResults += SpeechResultMapper.words(text.runs.map { run in
                            (String(text[run.range].characters), run.audioTimeRange.map { $0.start.seconds...max($0.start.seconds, $0.end.seconds) })
                        }, in: snapshot)
                    } else { finalResults.append(snapshot) }
                    let fraction = duration.flatMap { $0 > 0 ? cue.end / $0 : nil }
                    progress(.init(phase: .transcribing, fractionCompleted: fraction, completedAudioSeconds: cue.end))
                }
                try Task.checkCancellation()
                return finalResults
            } catch {
                self.collectionFailure = error
                await self.analyzer.cancelAndFinishNow()
                throw error
            }
        }
    }

    func analyze(url: URL, format: AVAudioFormat) async throws -> CMTime? {
        try Task.checkCancellation()
        let lastSample = try await MacSpeechInputAdapter.analyze(url: url, format: format, analyzer: analyzer)
        if let collectionFailure { throw collectionFailure }
        return lastSample
    }

    func finalize(through time: CMTime) async throws {
        try Task.checkCancellation()
        try await analyzer.finalizeAndFinish(through: time)
    }

    func finishCollectingResults() async throws -> [SpeechResultSnapshot] {
        guard let collector else { throw MacSpeechError.speechUnavailable }
        defer { self.collector = nil }
        return try await withTaskCancellationHandler {
            try await collector.value
        } onCancel: {
            collector.cancel()
        }
    }

    func cancel() async {
        cancelled = true
        installationProgress.cancel()
        preparationProgress.cancel()
        let pending = collector
        pending?.cancel()
        await analyzer.cancelAndFinishNow()
        _ = await pending?.result
        collector = nil
    }
}

/// Framework progress remains inside the engine; callers receive immutable value snapshots only.
private final class SpeechProgressObservation: Sendable {
    private struct State {
        var observation: NSKeyValueObservation?
        var progress: Progress?
        var cancelled = false
    }
    private let state = Mutex(State())

    func observe(_ frameworkProgress: Progress, phase: TranscriptGenerationProgress.Phase,
                 progress: @escaping @Sendable (TranscriptGenerationProgress) -> Void) {
        let observation = frameworkProgress.observe(\.fractionCompleted, options: [.initial, .new]) { value, _ in
            progress(.init(phase: phase, fractionCompleted: value.fractionCompleted))
        }
        let cancelled = state.withLock {
            $0.observation = observation
            $0.progress = frameworkProgress
            return $0.cancelled
        }
        if cancelled { frameworkProgress.cancel() }
    }

    func stopObserving() {
        state.withLock { $0.observation = nil; $0.progress = nil }
    }

    func cancel() {
        let progress = state.withLock { $0.cancelled = true; return $0.progress }
        progress?.cancel()
    }
}
