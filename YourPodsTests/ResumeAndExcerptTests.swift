import AVFoundation
import XCTest
@testable import YourPods

final class ResumeAndExcerptTests: XCTestCase {
    private var defaults: UserDefaults!
    private let suite = "reprise-\(UUID().uuidString)"

    override func setUp() { defaults = UserDefaults(suiteName: suite) }
    override func tearDown() { defaults.removePersistentDomain(forName: suite) }

    // MARK: - Reprise intelligente

    func test_theLongerThePause_theFurtherBack() {
        let expected: [(TimeInterval, TimeInterval)] = [(5, 0), (59, 0), (60, 3), (900, 10), (7200, 20), (200_000, 30), (-50, 0)]
        for (pause, back) in expected { XCTAssertEqual(ResumeRewind.seconds(afterPauseOf: pause), back, "\(pause)") }
    }

    func test_resume_goesBackOnce_andOnlyForAnEpisodeThatStopped() {
        let rewind = ResumeRewind(defaults: defaults), now = Date()
        XCTAssertEqual(rewind.position(resuming: "a", at: 500, now: now), 500)
        rewind.noteStop(of: "a", at: now.addingTimeInterval(-7200))
        rewind.noteStopIfPlaying("a", at: now)
        XCTAssertEqual(rewind.position(resuming: "b", at: 500, now: now), 500)
        XCTAssertEqual(rewind.position(resuming: "a", at: 500, now: now), 480)
        XCTAssertEqual(rewind.position(resuming: "a", at: 480, now: now), 480, "un deuxième appui ne recule pas encore")
        rewind.noteStop(of: "a", at: now.addingTimeInterval(-7200))
        XCTAssertEqual(rewind.position(resuming: "a", at: 8, now: now), 0)
    }

    func test_resume_canBeTurnedOff_andTheNotesStayFew() {
        let rewind = ResumeRewind(defaults: defaults), now = Date()
        for index in 0..<230 { rewind.noteStop(of: "e\(index)", at: now.addingTimeInterval(Double(index) - 100_000)) }
        XCTAssertEqual(defaults.dictionary(forKey: ResumeRewind.storageKey)?.count, 200)
        XCTAssertEqual(rewind.position(resuming: "e0", at: 500, now: now), 500, "les plus anciennes sont oubliées")
        defaults.set(false, forKey: ResumeRewind.enabledKey)
        XCTAssertEqual(rewind.position(resuming: "e229", at: 500, now: now), 500)
    }

    @MainActor
    func test_player_goesBackAfterALongPause_andAShortOneChangesNothing() async throws {
        let manager = AudioManager(queueDefaults: defaults)
        try await manager.awaitQueueRestoration()
        let item = QueueItem(id: "ep", title: "E", podcastTitle: "P", audioUrl: "https://example.com/ep.mp3", artworkUrl: nil, durationSeconds: 3600,
                             positionSeconds: 500, podcastUrl: "https://example.com/feed", pubDate: nil)
        manager.currentItem = item
        manager.currentPosition = 500
        ResumeRewind(defaults: defaults).noteStop(of: "ep", at: .now.addingTimeInterval(-5000))
        manager.play()
        XCTAssertEqual(manager.currentPosition, 480)
        manager.pause()
        manager.play()
        XCTAssertEqual(manager.currentPosition, 480)
        manager.pause()
    }

    // MARK: - Extrait

    func test_window_looksBack_andStaysInsideTheEpisode() {
        XCTAssertEqual(NoteExcerpt.window(around: 100, duration: 200), 75...105)
        XCTAssertEqual(NoteExcerpt.window(around: 10, duration: nil), 0...15)
        XCTAssertEqual(NoteExcerpt.window(around: 199, duration: 200), 174...200)
        XCTAssertEqual(NoteExcerpt.window(around: 500, duration: 200), 475...476, "une durée fausse ne fait pas planter")
    }

    func test_excerpt_takesTheLinesAroundTheMoment() {
        let cues = [("avant", 0.0), ("un", 78.0), (" deux ", 90.0), ("après", 110.0)].map { TranscriptCue(text: $0.0, start: $0.1, duration: 5) }
        XCTAssertEqual(NoteExcerpt(cues: cues, in: 75...105)?.text, "un deux")
        XCTAssertEqual(NoteExcerpt(cues: cues, in: 75...105)?.end, 95)
        XCTAssertNil(NoteExcerpt(cues: cues, in: 200...230))
    }

    func test_online_onlyMP3sOfAKnownLength_canBeCut() throws {
        XCTAssertTrue(AudioPiece.canCut(to: URL(string: "https://e.org/a.mp3?x=1")!, duration: 100))
        XCTAssertFalse(AudioPiece.canCut(to: URL(string: "https://e.org/a.mp3")!, duration: nil))
        XCTAssertFalse(AudioPiece.canCut(to: URL(string: "https://e.org/a.m4a")!, duration: 100))
        XCTAssertTrue(AudioPiece.canCut(to: URL(fileURLWithPath: "/a.m4b"), duration: nil))
        XCTAssertEqual(AudioPiece.bytes(of: 10...20, duration: 100, size: 1000), 100...200)
        XCTAssertEqual(AudioPiece.bytes(of: 95...130, duration: 100, size: 1000), 950...999)
        XCTAssertEqual(AudioPiece.bytes(of: 500...501, duration: 100, size: 1000), 999...999)
        XCTAssertEqual(AudioPiece.bytes(of: 10...20, duration: 100, size: 1500, header: 500), 600...700, "la pochette du début ne compte pas")
        XCTAssertEqual(AudioPiece.headerSize(Data([0x49, 0x44, 0x33, 3, 0, 0, 0, 0, 2, 1])), 267)
        XCTAssertEqual(AudioPiece.headerSize(Data([0xFF, 0xFB, 0, 0, 0, 0, 0, 0, 2, 1])), 0)
    }

    func test_variableRate_isSeenInTheFirstFrame() {
        XCTAssertTrue(AudioPiece.isVariable(Data([0xFF, 0xFB, 0x90]) + Data(count: 33) + Data("Xing".utf8)))
        XCTAssertFalse(AudioPiece.isVariable(Data([0xFF, 0xFB, 0x90]) + Data(count: 33) + Data("Info".utf8)))
    }

    private struct Ear: MacSpeechTranscribing {
        let heard: @Sendable (URL) async throws -> [TranscriptCue]
        func transcribe(audioFileURL: URL, locale: Locale, progress: @escaping @Sendable (TranscriptGenerationProgress) -> Void) async throws -> [TranscriptCue] { try await heard(audioFileURL) }
    }

    func test_listen_hearsOnlyThoseSeconds_andCountsFromTheStartOfTheEpisode() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: file) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000 * 60))
        buffer.frameLength = buffer.frameCapacity
        do { try AVAudioFile(forWriting: file, settings: format.settings).write(from: buffer) }
        let excerpt = try await NoteExcerpt.listen(to: file, in: 20...50, locale: Locale(identifier: "fr"), engine: Ear { piece in
            let length = try await AVURLAsset(url: piece).load(.duration).seconds
            return [TranscriptCue(text: "\(Int(length.rounded())) s", start: 2, duration: 3)]
        })
        XCTAssertEqual(excerpt?.text, "30 s")
        XCTAssertEqual(excerpt?.start, 22)
    }
}
