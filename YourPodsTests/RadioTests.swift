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
        func start(_ url: URL) { started.append(url); isOn = true }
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
