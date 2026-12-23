import AVFoundation
import Combine
import MediaPlayer
import Observation

/// Ce qu'un flux raconte pendant qu'il joue.
enum RadioStreamEvent: Equatable, Sendable { case playing, waiting, ended, title(String), shift(RadioShift?) }

/// Où on en est dans ce qui peut être réécouté, en secondes entières.
struct RadioShift: Equatable, Sendable {
    /// Le retard sur le direct.
    let behind: Int
    /// Le plus loin qu'on puisse reculer.
    let reach: Int

    /// Une radio part toujours avec quelques secondes de retard.
    static let live = 15
    var isLive: Bool { behind < Self.live }
}

@MainActor
protocol RadioStream: AnyObject {
    var onEvent: ((RadioStreamEvent) -> Void)? { get set }
    /// Rejoint la radio, là où on l'avait laissée si elle est encore gardée.
    func start(_ url: URL)
    /// Se tait sans rien oublier. Faux quand la radio ne peut pas attendre.
    func pause() -> Bool
    func resume()
    func seek(behind: Double)
    /// Se tait, mais continue à garder l'émission.
    func rest()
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
    /// Rien tant qu'on ne peut pas reculer.
    private(set) var shift: RadioShift?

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
    @ObservationIgnored private var isHeld = false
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
        if station.id == self.station?.id, state == .paused, isHeld { return carryOn() }
        if station.id != self.station?.id {
            cut()
            artwork = nil
        }
        self.station = station
        hasRefreshed = false
        retries = 0
        connect()
        loadLogo(of: station)
    }

    func toggle(_ station: RadioStation) {
        if station.id == self.station?.id, isMeantToPlay { pause() } else { play(station) }
    }

    /// L'émission attend si elle est gardée. Sinon on coupe, et la reprise rejoint l'antenne.
    func pause() {
        guard isMeantToPlay else { return }
        isHeld = state == .playing && stream.pause()
        if isHeld { guardian?.cancel() } else { cut() }
        state = .paused
        publish()
    }

    /// Reprend là où on s'était arrêté.
    private func carryOn() {
        isHeld = false
        wasInterrupted = false
        state = .connecting
        publish()
        work = Task { [activate] in
            await activate()
            guard !Task.isCancelled else { return }
            stream.resume()
            beginPatience()
        }
    }

    func skip(_ seconds: Double) {
        guard let shift else { return }
        seek(behind: Double(shift.behind) - seconds)
    }

    func seek(behind: Double) {
        guard let shift else { return }
        let behind = min(max(0, behind), Double(shift.reach))
        stream.seek(behind: behind)
        self.shift = RadioShift(behind: Int(behind), reach: shift.reach)
        publish()
    }

    func goLive() {
        seek(behind: 0)
        resume()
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
        isHeld = false
        title = nil
        shift = nil
    }

    private func connect(after delay: Duration? = nil) {
        guard let station else { return }
        work?.cancel()
        guardian?.cancel()
        stream.rest()
        isHeld = false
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
        if case .shift(let new) = event, isMeantToPlay || isHeld {
            guard new != shift else { return }
            shift = new
            return publish()
        }
        if event == .ended, isHeld {
            // Gardée ou non, elle est perdue : la reprise rejoindra l'antenne.
            cut()
            return publish()
        }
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
        case .shift: return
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
        let isLive = shift?.isLive ?? true
        var info: [String: Any] = [MPMediaItemPropertyTitle: title ?? station.name, MPNowPlayingInfoPropertyIsLiveStream: isLive,
                                   MPNowPlayingInfoPropertyPlaybackRate: state == .playing ? 1.0 : 0.0]
        if let shift, !isLive {
            info[MPMediaItemPropertyPlaybackDuration] = Double(shift.reach)
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = Double(shift.reach - shift.behind)
        }
        if title != nil { info[MPMediaItemPropertyArtist] = station.name }
        if let artwork, artwork.station == station.id { info[MPMediaItemPropertyArtwork] = artwork.image }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        holdCommands(true)
    }

    /// Tant que la radio tient le lecteur, l'écran verrouillé n'offre que ce qu'elle sait faire : reculer et avancer si l'émission est gardée.
    private func holdCommands(_ held: Bool) {
        let center = MPRemoteCommandCenter.shared()
        let canMove = !held || shift != nil
        for command in [center.skipForwardCommand, center.skipBackwardCommand, center.changePlaybackPositionCommand] where command.isEnabled != canMove { command.isEnabled = canMove }
        for command in [center.nextTrackCommand, center.previousTrackCommand, center.changePlaybackRateCommand] where command.isEnabled == held { command.isEnabled = !held }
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

/// Le flux réel, joué par AVPlayer : l'émission gardée sur l'appareil, ou l'adresse de la radio quand elle ne peut pas l'être.
@MainActor
private final class LiveRadioStream: NSObject, RadioStream, AVPlayerItemMetadataOutputPushDelegate {
    var onEvent: ((RadioStreamEvent) -> Void)?
    private var source: URL?
    private var recorder: RadioRecorder?
    private var server: RadioServer?
    private var player: AVPlayer?
    private var titles: ObjectIdentifier?
    private var watching: Set<AnyCancellable> = []
    private var work: Task<Void, Never>?
    private var ticking: Task<Void, Never>?
    private struct Place { let date: Date?, behind: Double, now: Date }
    /// L'endroit de l'émission où reprendre.
    private var held: Place?
    private var pausedAt: Date?
    private var heardTitle: String?
    /// Les radios dont la version longue n'a pas répondu.
    private var shortOnly: Set<URL> = []

    override init() {
        super.init()
        RadioRecorder.clean()
    }

    func start(_ url: URL) {
        if url != source { stop() }
        source = url
        work?.cancel()
        work = Task {
            let long = shortOnly.contains(url) ? nil : RadioStation.longer(url)
            if let recorder, await recorder.isOver {
                await recorder.end()
                self.recorder = nil
                held = nil
            }
            if long == nil, recorder == nil {
                let new = RadioRecorder(source: url)
                if await new.begin() {
                    guard !Task.isCancelled else { return await new.end() }
                    recorder = new
                }
            }
            guard !Task.isCancelled else { return }
            if let recorder {
                guard let server = try? RadioServer(recorder: recorder), let address = await server.open(), !Task.isCancelled else { return }
                self.server?.close()
                self.server = server
                listen(to: address)
            } else {
                listen(to: long ?? url)
            }
        }
    }

    private func listen(to url: URL) {
        silence()
        let item = AVPlayerItem(url: url)
        let titles = AVPlayerItemMetadataOutput(identifiers: nil)
        titles.setDelegate(self, queue: .main)
        item.add(titles)
        self.titles = ObjectIdentifier(titles)
        let player = AVPlayer(playerItem: item)
        // L'adresse gardée n'existe que sur cet appareil : AirPlay reçoit le son, jamais l'adresse.
        player.allowsExternalPlayback = false
        self.player = player
        item.publisher(for: \.status).receive(on: DispatchQueue.main).sink { [weak self] status in
            if status == .failed { self?.fail() }
            if status == .readyToPlay { self?.begin() }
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
                self?.fail()
            }.store(in: &watching)
        }
        ticking = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func begin() {
        guard let player, let item = player.currentItem else { return }
        guard let place = held else { return player.play() }
        held = nil
        Task {
            // Le lecteur se dit prêt avant de savoir jusqu'où il peut aller.
            for _ in 0..<30 where range == nil && self.player === player { try? await Task.sleep(for: .milliseconds(100)) }
            var target: Double?
            if let recorder, let date = place.date { target = await recorder.offset(of: date).map { (range?.lowerBound ?? 0) + $0 } }
            else if let range {
                // Le direct avance par à-coups de quelques secondes : mieux vaut en réentendre que d'en manquer.
                target = range.upperBound - place.behind - Date().timeIntervalSince(place.now) - 5
            }
            if let target, let range {
                await item.seek(to: CMTime(seconds: min(max(target, range.lowerBound), range.upperBound), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            }
            if self.player === player, pausedAt == nil { player.play() }
        }
    }

    /// La place qu'on a dans l'émission, pour la retrouver avec un autre lecteur.
    private var here: Place? {
        guard let item = player?.currentItem, let range, item.currentTime().isNumeric else { return nil }
        return Place(date: item.currentDate(), behind: range.upperBound - item.currentTime().seconds, now: Date())
    }

    private func fail() {
        if recorder == nil, let source, heardAnything == false { shortOnly.insert(source) }
        onEvent?(.ended)
    }

    private var heardAnything: Bool { (player?.currentItem?.currentTime().seconds ?? 0) > 0 && player?.currentItem?.status == .readyToPlay }

    private var range: ClosedRange<Double>? {
        guard let item = player?.currentItem, let first = item.seekableTimeRanges.first?.timeRangeValue, let last = item.seekableTimeRanges.last?.timeRangeValue else { return nil }
        let start = first.start.seconds, end = last.end.seconds
        return start.isFinite && end.isFinite && end >= start ? start...end : nil
    }

    private func tick() async {
        guard let player, let item = player.currentItem, item.status == .readyToPlay else { return }
        if let range, range.upperBound - range.lowerBound >= (recorder == nil ? 60 : 5), item.currentTime().isNumeric {
            let reach = Int(range.upperBound - range.lowerBound)
            onEvent?(.shift(RadioShift(behind: min(reach, max(0, Int(range.upperBound - item.currentTime().seconds))), reach: reach)))
        } else {
            onEvent?(.shift(nil))
        }
        guard let recorder, let date = item.currentDate(), let title = await recorder.title(at: date), title != heardTitle, self.player === player else { return }
        heardTitle = title
        onEvent?(.title(title))
    }

    func pause() -> Bool {
        guard let player, let range, recorder != nil || range.upperBound - range.lowerBound >= 60 else { return false }
        player.pause()
        pausedAt = Date()
        held = here
        return true
    }

    func resume() {
        guard let source else { return }
        let wasLong = pausedAt.map { Date().timeIntervalSince($0) > 10 } ?? true
        pausedAt = nil
        // Un appareil endormi a pu fermer le serveur : après une vraie pause, on en ouvre un autre, au même moment de l'émission.
        guard wasLong || player?.currentItem?.status != .readyToPlay, held != nil else {
            held = nil
            player?.play()
            return
        }
        start(source)
    }

    func seek(behind: Double) {
        guard let player, let item = player.currentItem, let range else { return }
        let target = max(range.lowerBound, range.upperBound - behind)
        item.cancelPendingSeeks()
        item.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: CMTime(seconds: 0.5, preferredTimescale: 600)) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.player === player, self.pausedAt != nil else { return }
                self.held = self.here
            }
        }
    }

    func rest() {
        work?.cancel()
        // Une coupure ne fait pas perdre sa place à qui écoutait en différé.
        if held == nil, let here, here.behind > 15 { held = here }
        pausedAt = nil
        silence()
    }

    private func silence() {
        watching = []
        ticking?.cancel()
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        titles = nil
        heardTitle = nil
    }

    func stop() {
        work?.cancel()
        silence()
        server?.close()
        server = nil
        if let recorder { Task { await recorder.end() } }
        recorder = nil
        source = nil
        held = nil
        pausedAt = nil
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
