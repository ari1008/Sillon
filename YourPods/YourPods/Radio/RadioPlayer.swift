import AVFoundation
import Combine
import MediaPlayer
import Observation

/// Ce qu'un flux raconte pendant qu'il joue.
enum RadioStreamEvent: Equatable, Sendable { case playing, waiting, ended, title(String) }

@MainActor
protocol RadioStream: AnyObject {
    var onEvent: ((RadioStreamEvent) -> Void)? { get set }
    func start(_ url: URL)
    func stop()
}

/// La radio en direct. Elle a son propre lecteur : ni file d'attente, ni position, ni historique, et l'épisode en cours garde sa place.
@Observable @MainActor
final class RadioPlayer {
    static let shared = RadioPlayer()

    enum State: Equatable { case idle, connecting, playing, paused, failed }

    private(set) var station: RadioStation?
    private(set) var state = State.idle
    /// Le titre ou l'émission que la radio annonce, quand elle le fait.
    private(set) var title: String?

    var isActive: Bool { station != nil }
    var isMeantToPlay: Bool { state == .connecting || state == .playing }

    /// Met l'épisode en pause avant que la radio parte.
    @ObservationIgnored var pauseEpisode: () -> Void = {}
    /// Rend l'écran verrouillé à l'épisode quand la radio est fermée.
    @ObservationIgnored var onClose: () -> Void = {}

    @ObservationIgnored private let stream: any RadioStream
    @ObservationIgnored private let activate: @Sendable () async -> Void
    @ObservationIgnored private let refresh: @Sendable (RadioStation) async -> RadioStation?
    @ObservationIgnored private let wait: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private let publishes: Bool
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var guardian: Task<Void, Never>?
    @ObservationIgnored private var retries = 0
    @ObservationIgnored private var hasRefreshed = false
    @ObservationIgnored private var wasInterrupted = false
    @ObservationIgnored private var watching: Set<AnyCancellable> = []
    @ObservationIgnored private var artwork: (station: String, image: MPMediaItemArtwork)?

    nonisolated static let delays: [Duration] = [.seconds(1), .seconds(3), .seconds(8)]
    nonisolated static let patience: Duration = .seconds(20)
    nonisolated static let steady: Duration = .seconds(30)

    init(stream: (any RadioStream)? = nil, publishes: Bool = true,
         activate: @escaping @Sendable () async -> Void = { await AVAudioSessionActivator().activate() },
         refresh: @escaping @Sendable (RadioStation) async -> RadioStation? = { await RadioDirectory().current($0) },
         wait: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.stream = stream ?? LiveRadioStream()
        self.publishes = publishes
        self.activate = activate
        self.refresh = refresh
        self.wait = wait
        self.stream.onEvent = { [weak self] in self?.hear($0) }
        if publishes { watchTheDevice() }
    }

    func play(_ station: RadioStation) {
        if station.id == self.station?.id, isMeantToPlay { return }
        pauseEpisode()
        if station.id != self.station?.id { artwork = nil }
        self.station = station
        hasRefreshed = false
        retries = 0
        connect()
        loadLogo(of: station)
    }

    func toggle(_ station: RadioStation) {
        if station.id == self.station?.id, isMeantToPlay { pause() } else { play(station) }
    }

    /// Un direct ne se met pas de côté : on coupe, et la reprise rejoint l'antenne.
    func pause() {
        guard isMeantToPlay else { return }
        cut()
        state = .paused
        publish()
    }

    func resume() { if let station { play(station) } }

    func close() {
        guard isActive else { return }
        cut()
        wasInterrupted = false
        station = nil
        artwork = nil
        state = .idle
        if publishes {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            holdCommands(false)
        }
        onClose()
    }

    /// Un appel, Siri, un réveil : la radio reprend après, si c'est cela qui l'a coupée.
    func interruption(began: Bool, shouldResume: Bool = false) {
        if began {
            guard isMeantToPlay else { return }
            pause()
            wasInterrupted = true
        } else if wasInterrupted {
            wasInterrupted = false
            if shouldResume { resume() }
        }
    }

    // MARK: - Le flux

    private func cut() {
        work?.cancel()
        guardian?.cancel()
        stream.stop()
        title = nil
    }

    private func connect(after delay: Duration? = nil) {
        guard let station else { return }
        cut()
        wasInterrupted = false
        state = .connecting
        publish()
        work = Task { [activate, wait] in
            if let delay { try? await wait(delay) }
            await activate()
            guard !Task.isCancelled else { return }
            stream.start(station.stream)
            beginPatience()
        }
    }

    /// Une radio qui ne répond ni oui ni non compte comme perdue.
    private func beginPatience() {
        guardian?.cancel()
        guardian = Task { [wait] in
            guard (try? await wait(Self.patience)) != nil, !Task.isCancelled else { return }
            lost()
        }
    }

    private func hear(_ event: RadioStreamEvent) {
        guard isMeantToPlay else { return }
        switch event {
        case .playing:
            guard state != .playing else { return }
            state = .playing
            guardian?.cancel()
            guardian = Task { [wait] in
                guard (try? await wait(Self.steady)) != nil, !Task.isCancelled else { return }
                retries = 0
            }
        case .waiting:
            guard state == .playing else { return }
            state = .connecting
            beginPatience()
        case .ended:
            return lost()
        case .title(let text):
            title = Self.readable(text, station: station?.name ?? "")
        }
        publish()
    }

    private func lost() {
        guard isMeantToPlay, let station else { return }
        if retries < Self.delays.count {
            retries += 1
            return connect(after: Self.delays[retries - 1])
        }
        cut()
        guard !hasRefreshed else {
            state = .failed
            return publish()
        }
        // L'adresse gardée dans les favoris a pu changer : l'annuaire a peut-être la nouvelle.
        hasRefreshed = true
        work = Task { [refresh] in
            let fresh = await refresh(station)
            guard !Task.isCancelled else { return }
            guard let fresh, fresh.stream != station.stream else {
                state = .failed
                return publish()
            }
            self.station = fresh
            RadioFavorites.shared.update(fresh)
            connect()
        }
    }

    /// Le titre annoncé, réparé et débarrassé de ce qui n'en est pas un.
    nonisolated static func readable(_ text: String, station: String) -> String? {
        var text = text
        // Beaucoup de radios envoient de l'UTF-8, lu comme du Latin-1 : « ChÃ©rie » pour « Chérie ».
        if let bytes = text.data(using: .isoLatin1), let fixed = String(data: bytes, encoding: .utf8) { text = fixed }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "-–|")))
        guard text.count > 1, text.count < 200, !text.contains("://"), text.caseInsensitiveCompare(station) != .orderedSame,
              text.contains(where: \.isLetter), !text.hasPrefix("{"), !text.hasPrefix("<") else { return nil }
        return text
    }

    // MARK: - L'appareil

    private func watchTheDevice() {
        #if os(iOS)
        NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification).receive(on: DispatchQueue.main).sink { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt, let kind = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            let options = AVAudioSession.InterruptionOptions(rawValue: note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
            self?.interruption(began: kind == .began, shouldResume: options.contains(.shouldResume))
        }.store(in: &watching)
        NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification).receive(on: DispatchQueue.main).sink { [weak self] note in
            // Les écouteurs sont débranchés : le son ne doit pas sortir par le haut-parleur.
            guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return }
            self?.pause()
        }.store(in: &watching)
        NotificationCenter.default.publisher(for: AVAudioSession.mediaServicesWereResetNotification).receive(on: DispatchQueue.main).sink { [weak self] _ in
            guard let self, self.isMeantToPlay else { return }
            self.connect()
        }.store(in: &watching)
        #endif
    }

    /// L'écran verrouillé et le centre de contrôle.
    private func publish() {
        guard publishes, let station else { return }
        var info: [String: Any] = [MPMediaItemPropertyTitle: title ?? station.name, MPNowPlayingInfoPropertyIsLiveStream: true,
                                   MPNowPlayingInfoPropertyPlaybackRate: state == .playing ? 1.0 : 0.0]
        if title != nil { info[MPMediaItemPropertyArtist] = station.name }
        if let artwork, artwork.station == station.id { info[MPMediaItemPropertyArtwork] = artwork.image }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        holdCommands(true)
    }

    /// Un direct n'avance ni ne recule : ces boutons disparaissent de l'écran verrouillé tant que la radio tient le lecteur.
    private func holdCommands(_ held: Bool) {
        let center = MPRemoteCommandCenter.shared()
        for command in [center.skipForwardCommand, center.skipBackwardCommand, center.nextTrackCommand, center.previousTrackCommand,
                        center.changePlaybackPositionCommand, center.changePlaybackRateCommand] { command.isEnabled = !held }
    }

    private func loadLogo(of station: RadioStation) {
        guard publishes, artwork == nil else { return }
        Task {
            for logo in station.logos {
                let image = await AudioManager.fetchArtwork(urlString: logo.absoluteString, io: .live)
                guard self.station?.id == station.id else { return }
                guard let image else { continue }
                artwork = (station.id, MPMediaItemArtwork(boundsSize: image.size) { @Sendable _ in image })
                return publish()
            }
        }
    }
}

/// Le flux réel, joué par AVPlayer. Un nouveau lecteur à chaque départ : rien d'un direct coupé ne revient plus tard.
@MainActor
private final class LiveRadioStream: NSObject, RadioStream, AVPlayerItemMetadataOutputPushDelegate {
    var onEvent: ((RadioStreamEvent) -> Void)?
    private var player: AVPlayer?
    private var titles: ObjectIdentifier?
    private var watching: Set<AnyCancellable> = []

    func start(_ url: URL) {
        stop()
        let item = AVPlayerItem(url: url)
        let titles = AVPlayerItemMetadataOutput(identifiers: nil)
        titles.setDelegate(self, queue: .main)
        item.add(titles)
        self.titles = ObjectIdentifier(titles)
        let player = AVPlayer(playerItem: item)
        self.player = player
        item.publisher(for: \.status).receive(on: DispatchQueue.main).sink { [weak self] in
            if $0 == .failed { self?.onEvent?(.ended) }
        }.store(in: &watching)
        player.publisher(for: \.timeControlStatus).removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] status in
            switch status {
            case .playing: self?.onEvent?(.playing)
            case .waitingToPlayAtSpecifiedRate: self?.onEvent?(.waiting)
            default: break
            }
        }.store(in: &watching)
        for name in [AVPlayerItem.didPlayToEndTimeNotification, AVPlayerItem.failedToPlayToEndTimeNotification] {
            NotificationCenter.default.publisher(for: name, object: item).receive(on: DispatchQueue.main).sink { [weak self] _ in
                self?.onEvent?(.ended)
            }.store(in: &watching)
        }
        player.play()
    }

    func stop() {
        watching = []
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        titles = nil
    }

    nonisolated func metadataOutput(_ output: AVPlayerItemMetadataOutput, didOutputTimedMetadataGroups groups: [AVTimedMetadataGroup], from track: AVPlayerItemTrack?) {
        let wanted: [AVMetadataIdentifier] = [.icyMetadataStreamTitle, .commonIdentifierTitle, .id3MetadataTitleDescription]
        guard let found = groups.last?.items.first(where: { $0.identifier.map(wanted.contains) == true }) else { return }
        // Concurrency-safety: an AVMetadataItem is immutable, and only the task below reads it.
        nonisolated(unsafe) let item = found
        let source = ObjectIdentifier(output)
        Task { @MainActor [weak self] in
            // Un titre de la radio d'avant peut arriver après le changement.
            guard let text = try? await item.load(.stringValue), self?.titles == source else { return }
            self?.onEvent?(.title(text))
        }
    }
}

/// Les radios gardées, dans l'ordre où on les a ajoutées. Elles font partie de la sauvegarde de l'app.
@Observable @MainActor
final class RadioFavorites {
    static let shared = RadioFavorites()
    static let key = "radio.favorites"

    private(set) var stations: [RadioStation]
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        stations = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([RadioStation].self, from: $0) } ?? []
    }

    func contains(_ station: RadioStation) -> Bool { stations.contains { $0.id == station.id } }

    func toggle(_ station: RadioStation) {
        if contains(station) { stations.removeAll { $0.id == station.id } } else { stations.append(station) }
        save()
    }

    /// Garde la nouvelle adresse d'une radio favorite.
    func update(_ station: RadioStation) {
        guard let place = stations.firstIndex(where: { $0.id == station.id }) else { return }
        stations[place] = station
        save()
    }

    private func save() { defaults.set(try? JSONEncoder().encode(stations), forKey: Self.key) }
}
