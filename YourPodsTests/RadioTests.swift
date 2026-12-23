import XCTest
@testable import YourPods

@MainActor
final class RadioTests: XCTestCase {
    // MARK: - L'annuaire

    private static func entry(_ name: String, id: String = UUID().uuidString, stream: String = "https://a.fr/live.mp3", logo: String = "",
                              country: String = "FR", tags: String = "", codec: String = "MP3") -> [String: Any] {
        ["stationuuid": id, "name": name, "url": stream, "url_resolved": stream, "favicon": logo, "countrycode": country, "tags": tags, "codec": codec]
    }

    private static func station(_ name: String, id: String? = nil, stream: String = "https://a.fr/live.mp3", logos: [String] = [], country: String = "FR",
                                tags: [String] = []) -> RadioStation {
        RadioStation(id: id ?? name, name: name, stream: URL(string: stream)!, logos: logos.map { URL(string: $0)! }, country: country, tags: tags)
    }

    private final class Calls: @unchecked Sendable {
        // Concurrency-safety: every access is under the lock.
        private let lock = NSLock()
        private var urls: [URL] = []
        func add(_ url: URL) { lock.withLock { urls.append(url) } }
        var all: [URL] { lock.withLock { urls } }
    }

    private static func directory(_ calls: Calls, failing: Set<String> = [], _ answer: [[String: Any]]) throws -> RadioDirectory {
        let data = try JSONSerialization.data(withJSONObject: answer)
        return RadioDirectory { request in
            let url = request.url!
            calls.add(url)
            if failing.contains(url.host()!) { throw URLError(.timedOut) }
            return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    func test_search_asksForTheNameCountryAndGenre_mostPlayedFirst() async throws {
        let calls = Calls()
        _ = try await Self.directory(calls, [Self.entry("RTL")]).stations(.init(name: " C+ & co ", country: "FR", genre: .eighties), page: 2)
        let url = try XCTUnwrap(calls.all.first)
        let items = Dictionary(uniqueKeysWithValues: URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.map { ($0.name, $0.value) })
        XCTAssertEqual(items["name"], "C+ & co")
        XCTAssertTrue(url.absoluteString.contains("C%2B"), "a bare + would be read as a space")
        XCTAssertEqual(items["countrycode"], "FR")
        XCTAssertEqual(items["tag"], "80s")
        XCTAssertEqual(items["order"], "clickcount")
        XCTAssertEqual(items["offset"], "200")
    }

    func test_whenAServerIsDown_theNextOneAnswers() async throws {
        let calls = Calls()
        let found = try await Self.directory(calls, failing: [RadioDirectory.hosts[0]], [Self.entry("RTL")]).stations(.init())
        XCTAssertEqual(found.stations.map(\.name), ["RTL"])
        XCTAssertEqual(calls.all.map { $0.host() }, Array(RadioDirectory.hosts.prefix(2)))
    }

    func test_whenEveryServerIsDown_theListSaysSo_andTryAgainWorks() async throws {
        let list = RadioList(directory: try Self.directory(Calls(), failing: Set(RadioDirectory.hosts), []))
        await list.load(.init())
        XCTAssertTrue(list.hasFailed)
        XCTAssertFalse(list.isLoading)
        await list.more(.init())
        XCTAssertTrue(list.hasFailed)
    }

    func test_entriesTheDeviceCannotPlay_areLeftOut() async throws {
        let found = try await Self.directory(Calls(), [
            Self.entry("Ogg", codec: "OGG"), Self.entry("  "), Self.entry("Bad", stream: "rtsp://a.fr/x"), Self.entry("  Radio \n Nova ", tags: "mp3, rock ,")
        ]).stations(.init())
        XCTAssertEqual(found.stations.map(\.name), ["Radio Nova"])
        XCTAssertEqual(found.stations.first?.tags, ["rock"])
        XCTAssertFalse(found.hasMore)
    }

    func test_wikimediaVectorLogos_becomeImagesTheSystemDraws() async throws {
        let found = try await Self.directory(Calls(), [Self.entry("Inter", logo: "https://upload.wikimedia.org/wikipedia/commons/a/a0/Inter.svg")]).stations(.init())
        XCTAssertEqual(found.stations.first?.logos.map(\.absoluteString),
                       ["https://upload.wikimedia.org/wikipedia/commons/thumb/a/a0/Inter.svg/250px-Inter.svg.png"])
    }

    func test_sameStationTwice_isShownOnce_withTheSecureAddressAndEveryLogo() {
        let merged = RadioStation.merged([
            Self.station("Chérie FM", id: "1", stream: "http://a.fr/1", logos: ["https://a.fr/1.png"]), Self.station("RTL", id: "2"),
            Self.station("cherie fm", id: "3", stream: "https://a.fr/3", logos: ["https://a.fr/3.png"]), Self.station("RTL", id: "4", country: "BE")
        ])
        XCTAssertEqual(merged.map(\.id), ["3", "2", "4"])
        XCTAssertEqual(merged[0].logos.count, 2)
    }

    func test_homeCountry() {
        XCTAssertEqual(RadioView.homeCountry(language: "fr-FR", region: "FR"), "FR")
        XCTAssertEqual(RadioView.homeCountry(language: "fr", region: "US"), "FR")
        XCTAssertEqual(RadioView.homeCountry(language: "fr-BE", region: "BE"), "BE")
        XCTAssertEqual(RadioView.homeCountry(language: "de-DE", region: "DE"), "DE")
        XCTAssertEqual(RadioView.homeCountry(language: nil, region: nil), "")
    }

    // MARK: - Le lecteur

    private final class FakeStream: RadioStream {
        var onEvent: ((RadioStreamEvent) -> Void)?
        var started: [URL] = []
        var isOn = false
        var canWait = false, resumed = 0, sought: [Double] = []
        func start(_ url: URL) { started.append(url); isOn = true }
        func pause() -> Bool { canWait }
        func resume() { resumed += 1 }
        func seek(behind: Double) { sought.append(behind) }
        func rest() { isOn = false }
        func stop() { isOn = false }
    }

    /// `wait` returns at once for the retry delays and never for the watchdogs.
    private static func player(_ stream: FakeStream, refresh: @escaping @Sendable (RadioStation) async -> RadioStation? = { _ in nil }) -> RadioPlayer {
        RadioPlayer(stream: stream, publishes: false, activate: {}, refresh: refresh,
                    wait: { if !RadioPlayer.delays.contains($0) { try await Task.sleep(for: .seconds(600)) } })
    }

    private func until(_ what: String, _ condition: () -> Bool) async {
        for _ in 0..<2000 where !condition() { try? await Task.sleep(for: .milliseconds(1)) }
        XCTAssertTrue(condition(), what)
    }

    func test_playing_pausesTheEpisode_thenGoesLive() async {
        let stream = FakeStream(), radio = Self.player(stream)
        var pauses = 0
        radio.pauseEpisode = { pauses += 1 }
        radio.play(Self.station("RTL"))
        XCTAssertEqual(pauses, 1)
        XCTAssertEqual(radio.state, .connecting)
        await until("started") { stream.isOn }
        stream.onEvent?(.playing)
        XCTAssertEqual(radio.state, .playing)
        stream.onEvent?(.title("Avant minuit"))
        XCTAssertEqual(radio.title, "Avant minuit")
        radio.play(Self.station("RTL"))
        XCTAssertEqual(pauses, 1, "already on: nothing restarts")
    }

    func test_pause_cutsTheStream_andResumeJoinsTheAirAgain() async {
        let stream = FakeStream(), radio = Self.player(stream)
        radio.play(Self.station("RTL"))
        await until("started") { stream.isOn }
        stream.onEvent?(.playing)
        radio.pause()
        XCTAssertFalse(stream.isOn)
        XCTAssertEqual(radio.state, .paused)
        stream.onEvent?(.ended)
        XCTAssertEqual(radio.state, .paused, "a late event never wakes a paused radio")
        radio.resume()
        await until("restarted") { stream.started.count == 2 }
    }

    func test_aLostStream_isRetried_thenLookedUpAgain_thenPlayed() async {
        let stream = FakeStream(), fresh = Self.station("RTL", stream: "https://b.fr/new")
        let radio = Self.player(stream) { _ in fresh }
        radio.play(Self.station("RTL"))
        for attempt in 1...4 {
            await until("attempt \(attempt)") { stream.isOn && stream.started.count == attempt }
            stream.onEvent?(.ended)
        }
        await until("new address") { stream.started.last == fresh.stream }
        stream.onEvent?(.playing)
        XCTAssertEqual(radio.state, .playing)
    }

    func test_aStationThatIsGone_endsInFailure() async {
        let stream = FakeStream(), radio = Self.player(stream)
        radio.play(Self.station("RTL"))
        for attempt in 1...4 {
            await until("attempt \(attempt)") { stream.isOn && stream.started.count == attempt }
            stream.onEvent?(.ended)
        }
        await until("failed") { radio.state == .failed }
        XCTAssertFalse(radio.isMeantToPlay)
        XCTAssertTrue(radio.isActive, "the bar stays, to try again")
    }

    func test_aCall_pausesTheRadio_andOnlyThatPauseIsUndone() async {
        let stream = FakeStream(), radio = Self.player(stream)
        radio.play(Self.station("RTL"))
        await until("started") { stream.isOn }
        radio.interruption(began: true)
        XCTAssertEqual(radio.state, .paused)
        radio.interruption(began: false, shouldResume: true)
        XCTAssertTrue(radio.isMeantToPlay)
        radio.pause()
        radio.interruption(began: true)
        radio.interruption(began: false, shouldResume: true)
        XCTAssertEqual(radio.state, .paused)
    }

    func test_closing_givesThePlayerBackToTheEpisode() async {
        let stream = FakeStream(), radio = Self.player(stream)
        var closed = 0
        radio.onClose = { closed += 1 }
        radio.close()
        XCTAssertEqual(closed, 0)
        radio.play(Self.station("RTL"))
        radio.close()
        XCTAssertEqual(closed, 1)
        XCTAssertFalse(radio.isActive)
        try? await Task.sleep(for: .milliseconds(20))
        XCTAssertFalse(stream.isOn, "a radio closed while connecting never starts")
    }

    func test_announcedTitles_areRepairedOrDropped() {
        XCTAssertEqual(RadioPlayer.readable("ChÃ©rie - Été", station: "X"), "ChÃ©rie - Été", "not valid UTF-8 once read back: left alone")
        XCTAssertEqual(RadioPlayer.readable("StromaÃ© - SantÃ©", station: "X"), "Stromaé - Santé")
        XCTAssertEqual(RadioPlayer.readable("Stromaé - Santé", station: "X"), "Stromaé - Santé")
        for junk in ["", " - ", "RTL", "rtl", "https://rtl.fr", "{\"a\":1}", "12"] { XCTAssertNil(RadioPlayer.readable(junk, station: "RTL"), junk) }
    }

    // MARK: - Revenir en arrière

    private func playing(_ stream: FakeStream, behind: Int = 0, reach: Int = 300) async -> RadioPlayer {
        let radio = Self.player(stream)
        stream.canWait = true
        radio.play(Self.station("RTL"))
        await until("started") { stream.isOn }
        stream.onEvent?(.playing)
        stream.onEvent?(.shift(RadioShift(behind: behind, reach: reach)))
        return radio
    }

    func test_aKeptStation_waitsWhilePaused_andResumesWhereItWas() async {
        let stream = FakeStream(), radio = await playing(stream)
        radio.pause()
        XCTAssertTrue(stream.isOn, "still kept while paused")
        stream.onEvent?(.shift(RadioShift(behind: 120, reach: 420)))
        XCTAssertEqual(radio.shift?.behind, 120, "the delay grows on screen during the pause")
        radio.resume()
        await until("resumed") { stream.resumed == 1 }
        XCTAssertEqual(stream.started.count, 1, "no new connection")
        stream.onEvent?(.playing)
        XCTAssertEqual(radio.shift, RadioShift(behind: 120, reach: 420))
    }

    func test_aKeptStationLostWhilePaused_joinsTheAirOnResume() async {
        let stream = FakeStream(), radio = await playing(stream)
        radio.pause()
        stream.onEvent?(.ended)
        XCTAssertEqual(radio.state, .paused)
        XCTAssertNil(radio.shift)
        radio.resume()
        await until("restarted") { stream.started.count == 2 }
    }

    func test_skipping_staysBetweenTheOldestMomentAndTheAir() async {
        let stream = FakeStream(), radio = await playing(stream, reach: 40)
        radio.skip(-15)
        radio.skip(-60)
        radio.skip(30)
        radio.skip(30)
        XCTAssertEqual(stream.sought, [15, 40, 10, 0])
        radio.seek(behind: 25)
        radio.goLive()
        XCTAssertEqual(radio.shift?.isLive, true)
    }

    func test_goingLive_whilePaused_playsAgain() async {
        let stream = FakeStream(), radio = await playing(stream, behind: 100)
        radio.pause()
        radio.goLive()
        await until("resumed") { stream.resumed == 1 }
        XCTAssertEqual(stream.sought, [0])
        XCTAssertTrue(radio.isMeantToPlay)
    }

    func test_anotherStation_forgetsThePlaceInTheFirstOne() async {
        let stream = FakeStream(), radio = await playing(stream, behind: 100)
        radio.play(Self.station("Nova", stream: "https://n.fr/live"))
        XCTAssertNil(radio.shift)
    }

    func test_theLockScreen_movesInTheBroadcast() async {
        let stream = FakeStream(), radio = await playing(stream, behind: 100), audio = AudioManager()
        audio.radio = radio
        audio.handleRemoteSkipBackward(15)
        audio.handleRemoteSkipForward(30)
        audio.handleRemoteChangePlaybackPosition(250)
        XCTAssertEqual(stream.sought, [115, 85, 50])
    }

    func test_stationsThatOfferFourHours_useThatStream() {
        func long(_ text: String) -> String? { RadioStation.longer(URL(string: text)!)?.pathComponents[2] }
        XCTAssertEqual(long("http://icecast.rtl.fr/rtl-1-44-128?listen=web"), "grouprtl")
        XCTAssertEqual(long("http://icecast.rtl2.fr/rtl2-1-44-128"), "grouprtl2")
        XCTAssertEqual(long("https://live.m6radio.quortex.io/webX/grouprtl/national/short/audio-64000/index.m3u8"), "grouprtl")
        XCTAssertEqual(long("https://live.m6radio.quortex.io/webX/groupfun/national/long/index.m3u8"), "groupfun")
        XCTAssertNil(long("https://live.m6radio.quortex.io/webX/webradio/rtl/201/audio-64000/index.m3u8"))
        XCTAssertNil(long("https://audio.bfmtv.com/rmcradio_128.mp3"))
    }

    // MARK: - L'enregistreur

    /// Une trame MP3 de 128 kbit/s à 44,1 kHz : 417 octets, 26 ms.
    nonisolated private static let frame: [UInt8] = [0xFF, 0xFB, 0x90, 0x00] + [UInt8](repeating: 0x55, count: 413)

    func test_frames_areFoundAcrossCutsAndNoise() {
        var mp3 = RadioFrames(kind: .mp3)
        let stream: [UInt8] = [0x12, 0xFF, 0xFB, 0x34] + (0..<10).flatMap { _ in Self.frame }
        let found = stride(from: 0, to: stream.count, by: 100).flatMap { mp3.add(Array(stream[$0..<min($0 + 100, stream.count)])) }
        XCTAssertEqual(found.count, 10)
        XCTAssertTrue(found.allSatisfy { Array($0.data) == Self.frame })
        XCTAssertEqual(found[0].seconds, 1152 / 44100, accuracy: 0.0001)
        var aac = RadioFrames(kind: .aac)
        let adts: [UInt8] = [0xFF, 0xF1, 0x50, 0x80, 0x02, 0x1F, 0xFC] + [UInt8](repeating: 1, count: 9)
        let whole = aac.add(adts + adts + adts)
        XCTAssertEqual(whole.map(\.data.count), [16, 16, 16])
        XCTAssertEqual(whole[0].seconds, 1024 / 44100, accuracy: 0.0001)
    }

    func test_titles_areTakenOutOfTheSound() {
        let text = Array("StreamTitle='L'After - RMC';StreamUrl='';".utf8), size = (text.count + 15) / 16
        let block: [UInt8] = [UInt8(size)] + text + [UInt8](repeating: 0, count: size * 16 - text.count)
        let stream = [UInt8](repeating: 1, count: 10) + block + [UInt8](repeating: 2, count: 10) + [UInt8(0)] + [UInt8](repeating: 3, count: 4)
        var icy = RadioTitles(interval: 10), sound: [UInt8] = [], titles: [String] = []
        for byte in stream {
            let part = icy.add([byte])
            sound += part.audio
            titles += part.titles
        }
        XCTAssertEqual(sound, [UInt8](repeating: 1, count: 10) + [UInt8](repeating: 2, count: 10) + [UInt8](repeating: 3, count: 4))
        XCTAssertEqual(titles, ["L'After - RMC"])
    }

    func test_playlists_areReadOrRefused() throws {
        let base = URL(string: "https://a.fr/x/live.m3u8?t=1")!
        let list = try XCTUnwrap(RadioPlaylist("#EXTM3U\r\n#EXT-X-TARGETDURATION:5\r\n#EXT-X-MEDIA-SEQUENCE:7\r\n#EXTINF:3.84,\r\na.ts?z=1\r\n#EXT-X-DISCONTINUITY\r\n#EXTINF:4,x\r\n/b.ts\r\n", at: base))
        XCTAssertEqual(list.pieces, [.init(number: 7, url: URL(string: "https://a.fr/x/a.ts?z=1")!, seconds: 3.84, breaks: false),
                                     .init(number: 8, url: URL(string: "https://a.fr/b.ts")!, seconds: 4, breaks: true)])
        XCTAssertTrue(list.isKeepable)
        let master = RadioPlaylist("#EXTM3U\n#EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=1,BANDWIDTH=64000\nlow.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=192000\nhigh.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=900000\nhuge.m3u8", at: base)
        XCTAssertEqual(master?.variant?.lastPathComponent, "high.m3u8")
        XCTAssertEqual(RadioPlaylist("#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI=\"k\"\n#EXTINF:4,\na.ts", at: base)?.isKeepable, false)
        XCTAssertNil(RadioPlaylist("<html>", at: base))
    }

    private final class FakeRadio: URLProtocol, @unchecked Sendable {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let type = request.url!.path() == "/ogg" ? "application/ogg" : "audio/mpeg"
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": type])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data([[UInt8]](repeating: RadioTests.frame, count: 400).joined()))
        }
        override func stopLoading() {}
    }

    private static func recorder(_ path: String) -> RadioRecorder {
        let settings = URLSessionConfiguration.ephemeral
        settings.protocolClasses = [FakeRadio.self]
        return RadioRecorder(source: URL(string: "https://a.fr/\(path)")!, session: URLSession(configuration: settings))
    }

    func test_theBroadcast_isKept_thenServedToThisDeviceOnly_thenErased() async throws {
        let recorder = Self.recorder("mp3")
        let isKept = await recorder.begin()
        XCTAssertTrue(isKept)
        let server = try RadioServer(recorder: recorder), opened = await server.open()
        let address = try XCTUnwrap(opened)
        XCTAssertEqual(address.host(), "127.0.0.1")
        let list = String(decoding: try await URLSession.shared.data(from: address).0, as: UTF8.self)
        XCTAssertTrue(list.contains("#EXT-X-MEDIA-SEQUENCE:0"))
        XCTAssertTrue(list.contains("#EXT-X-PROGRAM-DATE-TIME:"))
        let pieces = try XCTUnwrap(RadioPlaylist(list, at: address)).pieces
        XCTAssertGreaterThan(pieces.count, 3)
        let (sound, _) = try await URLSession.shared.data(from: pieces[1].url)
        XCTAssertEqual(sound.prefix(73), RadioRecorder.stamp(pieces[0].seconds))
        XCTAssertEqual((sound.count - 73) % 417, 0, "whole frames only")
        let stranger = URL(string: "/guess/live.m3u8", relativeTo: address)!
        let (_, refused) = try await URLSession.shared.data(from: stranger)
        XCTAssertEqual((refused as? HTTPURLResponse)?.statusCode, 404)
        let kept = await recorder.segments
        let offset = await recorder.offset(of: kept[2].date.addingTimeInterval(0.5))
        XCTAssertEqual(try XCTUnwrap(offset), kept[0].seconds + kept[1].seconds + 0.5, accuracy: 0.001)
        await recorder.end()
        let after = await recorder.file("0.mp3")
        XCTAssertNil(after)
        server.close()
    }

    func test_aSoundThatCannotBeKept_isLeftToTheSystem() async {
        let isKept = await Self.recorder("ogg").begin()
        XCTAssertFalse(isKept)
    }

    // MARK: - L'épisode et la radio

    func test_headphones_commandTheRadio_whileItIsOpen() async {
        let stream = FakeStream(), radio = Self.player(stream), audio = AudioManager()
        audio.radio = radio
        radio.play(Self.station("RTL"))
        audio.handleRemoteTogglePlayPause()
        XCTAssertEqual(radio.state, .paused)
        audio.handleRemotePlay()
        XCTAssertTrue(radio.isMeantToPlay)
        audio.handleRemotePause()
        XCTAssertEqual(radio.state, .paused)
    }

    // MARK: - Les favoris

    func test_favorites_areKept_andFollowANewAddress() throws {
        let name = "RadioTests-\(UUID())", defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let favorites = RadioFavorites(defaults: defaults)
        favorites.toggle(Self.station("RTL"))
        favorites.toggle(Self.station("Nova"))
        favorites.update(Self.station("RTL", stream: "https://b.fr/new"))
        favorites.update(Self.station("FIP"))
        let read = RadioFavorites(defaults: defaults)
        XCTAssertEqual(read.stations.map(\.name), ["RTL", "Nova"])
        XCTAssertEqual(read.stations[0].stream.absoluteString, "https://b.fr/new")
        read.toggle(Self.station("RTL"))
        XCTAssertFalse(read.contains(Self.station("RTL")))
        XCTAssertTrue(BackupService.keeps(key: RadioFavorites.key), "favorites are part of a backup")
    }
}
