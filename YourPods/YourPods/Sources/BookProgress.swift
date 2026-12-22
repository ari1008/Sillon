import SwiftUI

/// Où en est l'auditeur dans un livre entier, tous chapitres réunis.
struct BookProgress: Equatable {
    let total: TimeInterval
    let listened: TimeInterval
    let hasStarted: Bool

    init(episodes: [Episode]) {
        var total = 0.0, listened = 0.0
        for episode in episodes where !episode.isStale {
            let length = episode.duration ?? 0
            total += length
            listened += episode.isPlayed ? length : min(length, Double(episode.listenedSeconds))
        }
        self.total = total
        self.listened = listened
        hasStarted = episodes.contains { $0.isPlayed || $0.listenedSeconds > 0 }
    }

    var fraction: Double { total > 0 ? listened / total : 0 }
    var remaining: TimeInterval { total - listened }

    /// Le chapitre où reprendre : celui qui est commencé, sinon le premier qui n'est pas lu. Un livre fini reprend au début.
    static func resumePoint(in episodes: [Episode]) -> Episode? {
        let ordered = episodes.filter { $0.audioUrl != nil && !$0.isStale }.sorted { ($0.feedItemIndex ?? .max) < ($1.feedItemIndex ?? .max) }
        return ordered.last { !$0.isPlayed && $0.listenedSeconds > 0 } ?? ordered.first { !$0.isPlayed } ?? ordered.first
    }
}

/// En haut de la page d'un livre : l'avancement et le bouton qui reprend au bon endroit.
struct BookProgressRow: View {
    @Environment(PlayerManager.self) private var playerManager
    let podcast: Podcast

    var body: some View {
        let progress = BookProgress(episodes: podcast.episodes)
        let chapter = BookProgress.resumePoint(in: podcast.episodes)
        VStack(alignment: .leading, spacing: 10) {
            ProgressView(value: progress.fraction)
                .accessibilityHidden(true)
            Text(DurationFormatting.remaining(progress.remaining))
                .font(.caption)
                .foregroundStyle(.secondary)
            if let chapter, playerManager.currentEpisodeGuid != chapter.guid || !playerManager.isPlaying {
                Button {
                    if playerManager.currentEpisodeGuid == chapter.guid { playerManager.play() } else { playerManager.playEpisode(chapter) }
                } label: {
                    Label {
                        VStack(alignment: .leading) {
                            Text(progress.hasStarted ? Self.resume : Self.start).font(.headline)
                            Text(chapter.title).font(.caption).lineLimit(1)
                        }
                    } icon: { Image(systemName: "play.fill") }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(.vertical, 4)
    }

    private static let resume = LocalizedStringResource("book.resume", defaultValue: "Resume",
                                                        comment: "Button that goes on with an audiobook where the listener stopped.")
    private static let start = LocalizedStringResource("book.start", defaultValue: "Start the Book",
                                                       comment: "Button that starts an audiobook at its first chapter.")
}

/// Les chapitres d'un livre qui tient dans un seul fichier (M4B, MP4) : un toucher y va.
struct BookFileChapters: View {
    @Environment(PlayerManager.self) private var playerManager
    @Environment(DownloadManager.self) private var downloadManager
    let podcast: Podcast
    @State private var chapters: [Chapter] = []

    private var episode: Episode? { podcast.episodes.count == 1 ? podcast.episodes.first : nil }

    var body: some View {
        Group {
            if let episode, chapters.count > 1 {
                Section("\(chapters.count) chapters") {
                    ForEach(Array(chapters.enumerated()), id: \.offset) { index, chapter in
                        Button { play(episode, at: chapter.startTime) } label: { row(chapter, isCurrent: index == currentIndex(in: episode)) }
                            .buttonStyle(.plain)
                    }
                }
            }
        }
        .task(id: episode?.guid) {
            guard let episode, var item = QueueItem.from(episode: episode),
                  let file = downloadManager.localUrl(for: episode.guid) else { return }
            item.localFileUrl = file
            chapters = await EmbeddedChapterExtractor.shared.chapters(for: item).filter { !$0.isHidden }
        }
    }

    private func row(_ chapter: Chapter, isCurrent: Bool) -> some View {
        HStack {
            Text(chapter.title).fontWeight(isCurrent ? .bold : .regular)
            Spacer()
            Text(DurationFormatting.timestamp(chapter.startTime)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        .foregroundStyle(isCurrent ? Color.accentColor : .primary)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    private func currentIndex(in episode: Episode) -> Int? {
        let isPlaying = playerManager.currentEpisodeGuid == episode.guid
        let position = isPlaying ? playerManager.currentPosition : TimeInterval(episode.listenedSeconds)
        return chapters.lastIndex { $0.startTime <= position + 0.5 }
    }

    private func play(_ episode: Episode, at start: TimeInterval) {
        if playerManager.currentEpisodeGuid == episode.guid {
            playerManager.seek(to: start)
            playerManager.play()
        } else {
            playerManager.playEpisode(episode, position: start)
        }
    }
}
