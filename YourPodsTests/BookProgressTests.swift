import XCTest
@testable import YourPods

/// L'avancement d'un livre entier, et la minuterie qui s'arrête à la fin d'un chapitre.
@MainActor
final class BookProgressTests: XCTestCase {
    private func chapters(_ states: [(listened: Int, played: Bool)]) -> [Episode] {
        states.enumerated().map { index, state in
            let episode = Episode(guid: "c\(index)", title: "Chapitre \(index)")
            episode.audioUrl = "https://exemple.org/\(index).mp3"
            episode.durationSeconds = 100
            episode.feedItemIndex = index
            episode.listenedSeconds = state.listened
            episode.isPlayed = state.played
            return episode
        }
    }

    func test_progress_countsWholeChaptersAndTheStartedOne() {
        let progress = BookProgress(episodes: chapters([(0, true), (30, false), (0, false), (0, false)]))
        XCTAssertEqual(progress.total, 400)
        XCTAssertEqual(progress.listened, 130)
        XCTAssertEqual(progress.remaining, 270)
        XCTAssertTrue(progress.hasStarted)
        XCTAssertFalse(BookProgress(episodes: chapters([(0, false)])).hasStarted)
        XCTAssertEqual(BookProgress(episodes: []).fraction, 0)
    }

    func test_resumePoint() {
        func point(_ states: [(Int, Bool)]) -> String? { BookProgress.resumePoint(in: chapters(states).reversed())?.guid }
        XCTAssertEqual(point([(0, false), (0, false)]), "c0", "un livre neuf commence au début")
        XCTAssertEqual(point([(0, true), (30, false), (0, false)]), "c1", "le chapitre commencé")
        XCTAssertEqual(point([(0, true), (0, false), (0, false)]), "c1", "le premier non lu")
        XCTAssertEqual(point([(0, true), (0, true)]), "c0", "un livre fini reprend au début")
        XCTAssertNil(point([]))
    }

    // MARK: - Fin de chapitre

    private final class Listening { var position = 0.0; var rate = 1.0; var plays = true; let ends = [60.0, 200.0] }

    private func timer(_ clock: TestClock, _ listening: Listening) -> SleepTimerManager {
        let timer = SleepTimerManager(now: { clock.now })
        timer.isMeantToPlay = { listening.plays }
        timer.secondsLeftInChapter = { listening.ends.first { $0 > listening.position }.map { ($0 - listening.position) / listening.rate } }
        return timer
    }

    private func run(_ seconds: Int, _ timer: SleepTimerManager, _ clock: TestClock, _ listening: Listening) {
        for _ in 0..<seconds {
            clock.now += 1
            if listening.plays { listening.position += listening.rate }
            timer.tick()
        }
    }

    func test_endOfChapter_stopsAtTheChapterEnd_atTheListeningSpeed() {
        let clock = TestClock(), listening = Listening(); listening.rate = 2; listening.position = 20
        let timer = timer(clock, listening); var stopped = 0; timer.onTimerExpired = { stopped += 1 }
        timer.startEndOfChapter()
        XCTAssertEqual(timer.remainingSeconds, 20)
        run(18, timer, clock, listening); XCTAssertEqual(stopped, 0)
        run(3, timer, clock, listening)
        XCTAssertEqual(stopped, 1); XCTAssertFalse(timer.isActive); XCTAssertFalse(timer.stopsAtChapterEnd)
    }

    func test_endOfChapter_waitsWhilePaused_andFollowsASeek() {
        let clock = TestClock(), listening = Listening()
        let timer = timer(clock, listening); var stopped = 0; timer.onTimerExpired = { stopped += 1 }
        timer.startEndOfChapter()
        run(10, timer, clock, listening)
        listening.plays = false; run(300, timer, clock, listening)
        XCTAssertEqual(stopped, 0); XCTAssertTrue(timer.isActive)
        listening.plays = true; listening.position = 50; run(5, timer, clock, listening)
        XCTAssertEqual(stopped, 0)
        run(6, timer, clock, listening)
        XCTAssertEqual(stopped, 1)
    }

    func test_endOfChapter_needsAChapter_andExtendingMakesItADuration() {
        let clock = TestClock(), listening = Listening()
        let timer = timer(clock, listening)
        listening.position = 500; timer.startEndOfChapter(); XCTAssertFalse(timer.isActive, "pas de fin de chapitre devant")
        listening.position = 0; timer.startEndOfChapter(); timer.extend(minutes: 5)
        XCTAssertFalse(timer.stopsAtChapterEnd)
        run(100, timer, clock, listening); XCTAssertTrue(timer.isActive)
    }
}
