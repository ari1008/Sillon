import AVFoundation
import Observation
import SwiftUI

/// Réécoute un passage sans toucher à l'épisode en cours : il se met en pause et reprend où il en était.
@Observable @MainActor
final class PassagePlayer {
    private(set) var playing: String?
    @ObservationIgnored private var player: AVPlayer?
    @ObservationIgnored private var end: Task<Void, Never>?
    @ObservationIgnored private var resume: (() -> Void)?

    func toggle(_ id: String, audio: URL, from start: TimeInterval, to end: TimeInterval, over main: PlayerManager) {
        if playing == id { return stop() }
        // D'un passage à l'autre, l'épisode en cours attend toujours son tour.
        let resume = self.resume ?? (main.isPlaying ? { main.play() } : nil)
        self.resume = nil
        stop()
        if main.isPlaying { main.pause() }
        RadioPlayer.shared.pause()
        self.resume = resume
        let player = AVPlayer(url: audio)
        self.player = player
        playing = id
        self.end = Task { [weak self] in
            await AVAudioSessionActivator().activate()
            await player.seek(to: CMTime(seconds: start, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            guard !Task.isCancelled else { return }
            player.play()
            while !Task.isCancelled, player.currentTime().seconds < end, player.currentItem?.status != .failed {
                try? await Task.sleep(for: .milliseconds(100))
                // L'épisode a été relancé d'ailleurs : c'est lui que l'on veut entendre.
                if main.isPlaying { self?.resume = nil; break }
            }
            if !Task.isCancelled { self?.stop() }
        }
    }

    func stop() {
        end?.cancel()
        end = nil
        player?.pause()
        player = nil
        playing = nil
        resume?()
        resume = nil
    }
}

extension PlayerManager {
    /// Ouvre l'épisode d'une note à son passage, et s'arrête à la fin. Sans passage, à son moment.
    func playPassage(_ note: Annotation, episode: Episode?) {
        let clip = NoteEpisodeLink.clip(transcriptStartSec: note.transcriptStartSec, transcriptEndSec: note.transcriptEndSec)
        if let episode {
            if let clip { playClip(episode, range: clip) } else { playEpisode(episode, position: note.timestampSec) }
            return
        }
        // L'émission n'est plus suivie : la note en sait assez pour la lire.
        let item = QueueItem(id: note.episodeGuid ?? note.episodeUrl, title: note.episodeTitle ?? note.noteText, podcastTitle: note.podcastTitle ?? "",
                             audioUrl: note.episodeUrl, artworkUrl: note.artUrl, durationSeconds: note.durationSec.map { Int($0) },
                             podcastUrl: note.podcastUrl, pubDate: nil)
        Task { await audioManager.playEpisode(item, initialPosition: clip.map { TimeInterval($0.startSec) } ?? note.timestampSec, preserveCurrent: true, clip: clip) }
    }
}

/// Lit le passage touché dans un rappel ou un widget, dès que l'app est prête.
struct PassageOpener: ViewModifier {
    @Environment(PodcastManager.self) private var podcastManager
    @Environment(PlayerManager.self) private var playerManager

    func body(content: Content) -> some View {
        content.task(id: PassageInbox.shared.opened) {
            guard let id = PassageInbox.shared.opened else { return }
            // Au démarrage, la file d'attente revient d'abord : sinon elle reprendrait la place du passage.
            try? await playerManager.audioManager.awaitQueueRestoration()
            guard !Task.isCancelled else { return }
            if let note = podcastManager.annotationService.annotation(id: id) {
                playerManager.playPassage(note, episode: note.episodeGuid.flatMap { guid in
                    let copies = podcastManager.episodes(withGuids: [guid])
                    return copies.first { $0.podcast?.url == note.podcastUrl } ?? copies.first
                })
            }
            PassageInbox.shared.opened = nil
        }
    }
}

/// Le bouton qui réécoute un passage, ou l'arrête.
struct PassageListenLabel: View {
    let isPlaying: Bool

    static var listen: String { String(localized: "note.passage.listen", defaultValue: "Listen to the Passage", comment: "Button that plays the saved stretch of an episode.") }

    var body: some View {
        if isPlaying {
            Label { Text(LocalizedStringResource("note.passage.stop", defaultValue: "Stop", comment: "Button that stops playing the saved stretch of an episode.")) } icon: { Image(systemName: "stop.circle.fill") }
        } else {
            Label { Text(verbatim: Self.listen) } icon: { Image(systemName: "play.circle.fill") }
        }
    }
}
