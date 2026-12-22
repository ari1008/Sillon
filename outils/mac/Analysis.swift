import Foundation
import Speech

enum Analysis {
    struct UnsupportedLanguage: Error {}

    static func sentences(of file: URL, language: String) async throws -> [TranscriptCue] {
        guard let locale = MacSpeechLocalePolicy.locale(feedLanguage: language, supported: await SpeechTranscriber.supportedLocales) else { throw UnsupportedLanguage() }
        return AdFinder.sentences(from: try await SpeechAnalyzerTranscriptEngine.wordByWord.transcribe(audioFileURL: file, locale: locale) { _ in })
    }
}
