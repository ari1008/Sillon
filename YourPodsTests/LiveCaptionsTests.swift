import XCTest
@testable import YourPods

@MainActor
final class LiveCaptionsTests: XCTestCase {
    private func words(_ text: String, from start: Double = 0, each: Double = 0.5) -> [TranscriptCue] {
        text.split(separator: " ").enumerated().map { TranscriptCue(text: " \($1)", start: start + Double($0) * each, duration: each) }
    }

    func test_lines_stopAtSentences_silences_andLength() {
        let lines = CaptionLines.lines(from: words("Il était une fois un petit garçon. Il partit") + words("loin", from: 20))
        XCTAssertEqual(lines.map(\.text), ["Il était une fois un petit garçon.", "Il partit", "loin"])
        XCTAssertEqual(lines[1].start, 3.5)
        XCTAssertEqual(lines[0].end, 3.5)
        let long = CaptionLines.lines(from: words(String(repeating: "parole ", count: 60)))
        XCTAssertTrue(long.allSatisfy { $0.text.count <= CaptionLines.longest })
        XCTAssertEqual(long.map(\.text).joined(separator: " ").split(separator: " ").count, 60, "aucun mot perdu")
    }

    func test_aLongParagraph_isSharedOutOverItsTime() {
        let cue = TranscriptCue(text: String(repeating: "parole ", count: 40), start: 100, duration: 40)
        let lines = CaptionLines.split([cue, TranscriptCue(text: "Court", start: 90, duration: 2)])
        XCTAssertEqual(lines.first?.text, "Court")
        XCTAssertGreaterThan(lines.count, 3)
        XCTAssertEqual(lines[1].start, 100)
        XCTAssertEqual(lines.last?.end ?? 0, 140, accuracy: 0.01)
    }

    func test_untimedTranscripts_areNotSubtitles() {
        XCTAssertFalse(CaptionLines.areTimed([TranscriptCue(text: "tout", start: 0, duration: 0)]))
        XCTAssertFalse(CaptionLines.areTimed((0..<9).map { TranscriptCue(text: "\($0)", start: 0, duration: 0) }))
        XCTAssertTrue(CaptionLines.areTimed(words("un deux trois")))
    }

    func test_theLineShown_isTheOneBeingSaid_andLeavesAfterASilence() {
        let lines = [TranscriptCue(text: "a", start: 1, duration: 2), TranscriptCue(text: "b", start: 3, duration: 2), TranscriptCue(text: "c", start: 30, duration: 2)]
        XCTAssertNil(CaptionLines.index(in: lines, at: 0))
        XCTAssertEqual(CaptionLines.index(in: lines, at: 3), 1)
        XCTAssertEqual(CaptionLines.index(in: lines, at: 7.9), 1)
        XCTAssertNil(CaptionLines.index(in: lines, at: 9))
        XCTAssertEqual(CaptionLines.index(in: lines, at: 31), 2)
        XCTAssertNil(CaptionLines.index(in: [], at: 3))
    }

    func test_pieces_stayALittleAhead_andAWordOnTheEdgeIsWrittenOnce() async {
        let captions = LiveCaptions()
        // Un mot par seconde, dont un à cheval sur 30 s.
        let hear: LiveCaptions.Hear = { window in
            stride(from: 0.4, to: 95, by: 1).filter { $0 >= window.lowerBound && $0 + 1 <= window.upperBound }
                .map { TranscriptCue(text: " m\(Int($0))", start: $0, duration: 1) }
        }
        XCTAssertEqual(captions.next(at: 5, duration: 95), 0)
        for expected in [0, 1, 2] {
            XCTAssertEqual(captions.next(at: 5, duration: 95), expected)
            await captions.listen(to: expected, duration: 95, hear: hear)
        }
        XCTAssertNil(captions.next(at: 5, duration: 95), "deux morceaux d'avance suffisent")
        XCTAssertEqual(captions.next(at: 61, duration: 95), 3)
        XCTAssertNil(captions.next(at: 61, duration: 90), "rien après la fin")
        XCTAssertEqual(captions.lines.map(\.text).joined(separator: " "), (0..<90).map { "m\($0)" }.joined(separator: " "))
    }

    func test_twoHearingsWithDifferentTimes_areJoinedOnTheirWords() {
        func cues(_ words: [(String, Double)]) -> [TranscriptCue] { words.map { TranscriptCue(text: " " + $0.0, start: $0.1, duration: 0.2) } }
        let joined = LiveCaptions.joined([
            0: cues([("dans", 28), ("le", 28.5), ("Club,", 29), ("il", 29.4), ("n'y", 29.7), ("avait", 30.1)]),
            1: cues([("Le", 26.5), ("Club", 27), ("il", 27.3), ("n'y", 27.8), ("avait", 28.4), ("pas", 29), ("un", 29.6), ("bras", 30.3)])])
        XCTAssertEqual(joined.map(\.text).joined(), " dans le Club, il n'y avait pas un bras")
        let apart = LiveCaptions.joined([0: cues([("un", 5)]), 2: cues([("avant", 59), ("deux", 61)])])
        XCTAssertEqual(apart.map(\.text).joined(), " un deux")
    }

    func test_wordFragmentsWithoutATime_stayWithTheirWord() {
        let phrase = SpeechResultSnapshot(isFinal: true, text: "Le demeure", start: 3, duration: 2)
        let words = SpeechResultMapper.words([("Le", 3...3.5), (" de", 3.5...4), ("meu", nil), ("re", 4...5), (" fin", nil)], in: phrase)
        XCTAssertEqual(words.map(\.text), ["Le", " demeure", " fin"])
        XCTAssertEqual(words.map(\.start), [3, 3.5, 5])
    }

    func test_aFailingPiece_isTriedThreeTimes_andAnIrregularFileAsksForTheDownload() async {
        let captions = LiveCaptions()
        for _ in 0..<3 {
            XCTAssertEqual(captions.next(at: 0, duration: 20), 0)
            await captions.listen(to: 0, duration: 20) { _ in throw URLError(.timedOut) }
        }
        XCTAssertNil(captions.next(at: 0, duration: 20))
        XCTAssertEqual(captions.problem, .failed)
        await captions.listen(to: 0, duration: 20) { _ in throw AudioPiece.NeedsDownload() }
        XCTAssertEqual(captions.problem, .needsDownload)
        await captions.follow(position: { 0 }, duration: { 20 }) { _ in XCTFail("il n'insiste pas"); return [] }
    }
}
