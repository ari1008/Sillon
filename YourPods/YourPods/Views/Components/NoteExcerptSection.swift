import Speech
import SwiftUI

/// Dans l'éditeur de note : le texte de ce qui se disait. Il vient de la transcription si elle existe, sinon l'appareil écoute
/// les secondes autour du marque-page.
struct NoteExcerptSection: View {
    let episodeID: TranscriptEpisodeID?
    let audio: URL?
    let language: String?
    let moment: TimeInterval
    let duration: TimeInterval?
    /// Le passage que l'on a réglé soi-même, s'il y en a un.
    var chosen: ClosedRange<TimeInterval>?
    @Binding var excerpt: NoteExcerpt?

    @Environment(\.transcriptPresentation) private var presentation
    @State private var phase = Phase.looking
    @State private var isRemoved = false
    private static let longest: TimeInterval = 300

    private enum Phase { case looking, needsModel(Locale), listening, nothing, unavailable }

    var body: some View {
        Group {
            if let excerpt {
                Section {
                    Text(verbatim: excerpt.text)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .italic()
                    Button(role: .destructive) { self.excerpt = nil; isRemoved = true; phase = .unavailable } label: {
                        Text(LocalizedStringResource("note.excerpt.remove", defaultValue: "Remove Excerpt", comment: "Button that removes the quoted text from a new note."))
                    }
                } header: { title }
            } else {
                switch phase {
                case .looking, .unavailable:
                    EmptyView()
                case .listening:
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text(LocalizedStringResource("note.excerpt.listening", defaultValue: "Writing down what was said…", comment: "Shown while the seconds around a bookmark are transcribed."))
                                .foregroundStyle(.secondary)
                        }
                    } header: { title }
                case .nothing:
                    Section {
                        Text(LocalizedStringResource("note.excerpt.nothing", defaultValue: "No words were recognized at this moment.", comment: "Shown when the seconds around a bookmark hold no recognizable speech."))
                            .foregroundStyle(.secondary)
                    } header: { title }
                case .needsModel(let locale):
                    Section {
                        Button { Task { await listen(locale) } } label: {
                            Text(LocalizedStringResource("note.excerpt.add", defaultValue: "Add What Was Said", comment: "Button that transcribes the seconds around a bookmark and adds them to the note."))
                        }
                    } header: { title } footer: {
                        Text(LocalizedStringResource("note.excerpt.model", defaultValue: "The first time, the device downloads Apple’s speech model for this language.", comment: "Explains that adding the text of a bookmark downloads a speech recognition model once."))
                    }
                }
            }
        }
        .task(id: chosen) {
            if let chosen {
                guard !isRemoved, chosen.upperBound - chosen.lowerBound <= Self.longest else { return }
                // Le réglage se fait en plusieurs touches : on attend qu'il se pose.
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                excerpt = nil
                phase = .looking
            }
            await look()
        }
    }

    private var title: Text {
        Text(LocalizedStringResource("note.excerpt.title", defaultValue: "Excerpt", comment: "Heading above the text of what was being said at a bookmark."))
    }

    private var window: ClosedRange<TimeInterval> { chosen ?? NoteExcerpt.window(around: moment, duration: duration) }

    private func look() async {
        guard excerpt == nil, case .looking = phase else { return }
        if let episodeID, let presentation {
            for source in [TranscriptRecordSource.publisher, .generatedOnThisMac] {
                if let record = await presentation.savedRecord(for: episodeID, source: source), let found = NoteExcerpt(cues: record.cues, in: window) {
                    excerpt = found
                    return
                }
            }
        }
        guard #available(iOS 26, macOS 26, *), let audio, AudioPiece.canCut(to: audio, duration: duration), SpeechTranscriber.isAvailable,
              let locale = MacSpeechLocalePolicy.locale(feedLanguage: language ?? Locale.current.identifier, supported: await SpeechTranscriber.supportedLocales) else {
            phase = .unavailable
            return
        }
        if await SpeechAnalyzerTranscriptEngine().languageModelInstalled(for: locale) { await listen(locale) } else { phase = .needsModel(locale) }
    }

    private func listen(_ locale: Locale) async {
        guard #available(iOS 26, macOS 26, *), let audio else { return }
        phase = .listening
        do {
            excerpt = try await NoteExcerpt.listen(to: audio, in: window, duration: duration, locale: locale, engine: SpeechAnalyzerTranscriptEngine())
            phase = .nothing
        } catch { phase = Task.isCancelled ? .looking : .needsModel(locale) }
    }
}
