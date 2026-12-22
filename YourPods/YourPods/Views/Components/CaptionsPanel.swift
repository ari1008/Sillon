import Speech
import SwiftUI

/// Les sous-titres dans le lecteur : la ligne qui se dit, et la suivante.
struct CaptionsPanel: View {
    let episode: TranscriptEpisodeDescriptor
    let audio: URL?
    let language: String?

    @Environment(PlayerManager.self) private var playerManager
    @Environment(\.transcriptPresentation) private var presentation
    @State private var captions = LiveCaptions()
    @State private var phase = Phase.looking
    /// La première fois, la reconnaissance vocale de cette langue se télécharge : c'est à l'auditeur de le demander.
    @State private var acceptsModel = false

    private enum Phase { case looking, complete, needsModel, live, unavailable }

    var body: some View {
        let position = playerManager.currentPosition
        let current = CaptionLines.index(in: captions.lines, at: position)
        VStack(spacing: 6) {
            if let current {
                Text(verbatim: captions.lines[current].text)
                    .font(.title3.weight(.semibold))
                    .contentTransition(.opacity)
                if captions.lines.indices.contains(current + 1) {
                    Text(verbatim: captions.lines[current + 1].text)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            } else {
                status(at: position)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, minHeight: 104)
        .task(id: acceptsModel) { await start() }
    }

    @ViewBuilder
    private func status(at position: TimeInterval) -> some View {
        switch phase {
        case .looking:
            ProgressView()
        case .complete:
            EmptyView()
        case .unavailable:
            Text(LocalizedStringResource("captions.unavailable", defaultValue: "No subtitles for this episode: it has no transcript, and this device cannot write one in its language.", comment: "Shown in the player when subtitles cannot be made for the current episode."))
        case .needsModel:
            Button { acceptsModel = true } label: {
                Text(LocalizedStringResource("captions.download", defaultValue: "Download the Language and Start", comment: "Button in the player that downloads Apple's speech model and starts subtitles."))
            }
            .buttonStyle(.bordered)
        case .live:
            if captions.problem == .needsDownload {
                Text(LocalizedStringResource("captions.needsDownload", defaultValue: "Download this episode to get its subtitles.", comment: "Shown in the player when the audio format cannot be read piece by piece online."))
            } else if captions.problem == .failed {
                Text(LocalizedStringResource("captions.failed", defaultValue: "The subtitles could not be written here.", comment: "Shown in the player when transcribing the current seconds failed."))
            } else if !captions.isHeard(position) {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(LocalizedStringResource("captions.preparing", defaultValue: "Listening to the next words…", comment: "Shown in the player while the device transcribes the coming seconds."))
                }
            }
        }
    }

    private func start() async {
        switch phase {
        case .complete, .unavailable: return
        case .live, .needsModel: break
        case .looking: if await findTranscript() { return }
        }
        guard !Task.isCancelled else { return }
        guard #available(iOS 26, macOS 26, *), let locale = await locale() else {
            phase = .unavailable
            return
        }
        if !acceptsModel, await !SpeechAnalyzerTranscriptEngine().languageModelInstalled(for: locale) {
            phase = .needsModel
            return
        }
        await listen(locale)
    }

    /// La transcription de l'auteur ou celle déjà faite sur l'appareil, si elle suit la voix.
    private func findTranscript() async -> Bool {
        if let presentation {
            for source in [TranscriptRecordSource.publisher, .generatedOnThisMac] {
                if let record = await presentation.savedRecord(for: episode.id, source: source), show(record.cues) { return true }
            }
        }
        if let url = episode.transcriptURL, let transcript = await TranscriptService.shared.fetchTranscript(url: url, type: episode.transcriptType),
           show(transcript.items.map { TranscriptCue(item: $0) }) { return true }
        return false
    }

    private func show(_ cues: [TranscriptCue]) -> Bool {
        guard CaptionLines.areTimed(cues) else { return false }
        captions.show(cues)
        phase = .complete
        return true
    }

    private func locale() async -> Locale? {
        guard #available(iOS 26, macOS 26, *), audio != nil, SpeechTranscriber.isAvailable else { return nil }
        return MacSpeechLocalePolicy.locale(feedLanguage: language ?? Locale.current.identifier, supported: await SpeechTranscriber.supportedLocales)
    }

    private func listen(_ locale: Locale) async {
        guard #available(iOS 26, macOS 26, *), let audio else { return }
        phase = .live
        let player = playerManager
        await captions.follow(position: { player.currentPosition }, duration: { player.currentDuration }) { [duration = player.currentDuration] window in
            try await AudioPiece.hear(audio, in: window, duration: duration, locale: locale, engine: SpeechAnalyzerTranscriptEngine.wordByWord)
        }
    }
}
