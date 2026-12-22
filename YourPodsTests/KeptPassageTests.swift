import SwiftData
import UserNotifications
import XCTest
@testable import YourPods

@MainActor
final class KeptPassageTests: XCTestCase {
    // Concurrency-safety: chaque test l'appelle à son tour, jamais deux appels à la fois.
    private final class Center: PassageReminders.Center, @unchecked Sendable {
        var requests: [UNNotificationRequest] = []
        func add(_ request: UNNotificationRequest) async throws { requests.removeAll { $0.identifier == request.identifier }; requests.append(request) }
        func pendingNotificationRequests() async -> [UNNotificationRequest] { requests }
        func removePendingNotificationRequests(withIdentifiers identifiers: [String]) { requests.removeAll { identifiers.contains($0.identifier) } }
        func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool { true }
    }

    private func passage(_ id: String, _ text: String = "texte") -> KeptPassage {
        KeptPassage(id: id, text: text, episode: "Épisode", podcast: "Émission", start: 12)
    }

    func test_reminder_isScheduled_moved_andRemoved_withoutTouchingOtherNotifications() async throws {
        let center = Center(), reminders = PassageReminders(center: center)
        center.requests = [UNNotificationRequest(identifier: "episode.1", content: UNMutableNotificationContent(), trigger: nil)]
        let date = PassageReminders.suggestion()
        try await reminders.set(date, for: passage("a", "Ce qui se dit"))
        try await reminders.set(date.addingTimeInterval(3600), for: passage("a", "Ce qui se dit"))
        try await reminders.set(date, for: passage("b"))
        XCTAssertEqual(center.requests.count, 3)
        XCTAssertEqual(center.requests.first { $0.identifier == "passage.a" }?.content.body, "Ce qui se dit")
        let dates = await reminders.dates()
        XCTAssertEqual(dates["a"], date.addingTimeInterval(3600))
        try await reminders.set(nil, for: passage("a"))
        try await reminders.set(.now.addingTimeInterval(-60), for: passage("b"))
        let late = await reminders.dates()
        XCTAssertGreaterThan(try XCTUnwrap(late["b"]), .now, "une minute déjà passée glisse à la suivante")
        await reminders.remove(["b"])
        XCTAssertEqual(center.requests.map(\.identifier), ["episode.1"])
        try await reminders.set(date, for: passage("c"))
        await reminders.removeAll()
        XCTAssertEqual(center.requests.map(\.identifier), ["episode.1"])
    }

    func test_link_findsItsPassage_andNothingElse() throws {
        XCTAssertEqual(KeptPassage.id(in: try XCTUnwrap(passage("ab-12").url)), "ab-12")
        XCTAssertNil(KeptPassage.id(in: try XCTUnwrap(URL(string: "yourpods://episode?id=ab"))))
        XCTAssertNil(DeepLinkParser.parse(try XCTUnwrap(passage("a").url)))
    }

    func test_widget_getsTheLatest_andTheSmallOneTurns() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "KeptPassageTests"))
        defer { defaults.removePersistentDomain(forName: "KeptPassageTests") }
        let all = (0..<25).map { passage("\($0)") }
        XCTAssertTrue(KeptPassages.write(all, to: defaults))
        XCTAssertFalse(KeptPassages.write(all, to: defaults), "rien n'a changé")
        XCTAssertEqual(KeptPassages.read(from: defaults).count, KeptPassages.limit)
        let now = Date(timeIntervalSince1970: 0)
        XCTAssertEqual(KeptPassages.shown(all, count: 2, at: now).map(\.id), ["0", "1"])
        XCTAssertEqual(KeptPassages.shown(all, count: 1, at: now.addingTimeInterval(KeptPassages.turn * 3)).map(\.id), ["3"])
        XCTAssertTrue(KeptPassages.shown([], count: 1, at: now).isEmpty)
    }

    func test_moment_readsLikeAClock() {
        XCTAssertEqual([0, 229.9, 3723, .nan].map { KeptPassage(id: "a", text: "", episode: "", podcast: "", start: $0).moment }, ["0:00", "3:49", "1:02:03", "0:00"])
    }

    func test_onlyNotesWithAnExcerpt_arePassages_andEveryChangeIsAnnounced() throws {
        let container = try ModelContainer(for: Annotation.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true, cloudKitDatabase: .none))
        let service = AnnotationService(modelContext: container.mainContext)
        var changes = 0
        service.onChange = { changes += 1 }
        let simple = try XCTUnwrap(service.createAnnotation(episodeUrl: "https://e.org/a.mp3", podcastUrl: "https://e.org/f", timestampSec: 5, noteText: "simple"))
        let kept = try XCTUnwrap(service.createAnnotation(episodeUrl: "https://e.org/a.mp3", podcastUrl: "https://e.org/f", timestampSec: 40, noteText: "ma note",
                                                          transcriptText: "les mots", transcriptStartSec: 30, transcriptEndSec: 50, episodeTitle: "Titre"))
        XCTAssertNil(KeptPassage(simple))
        XCTAssertEqual(KeptPassage(kept), KeptPassage(id: kept.annotationId, text: "les mots", episode: "Titre", podcast: "", start: 30))
        XCTAssertTrue(service.deleteAnnotation(id: kept.annotationId))
        XCTAssertNil(KeptPassage(kept))
        XCTAssertEqual(changes, 3)
    }

    /// La forme `async` rend sa réponse hors du fil principal : UIKit ferme l'app quand on touche la notification.
    @MainActor func test_touchingAReminder_opensItsPassage_andAnswersOnTheMainThread() throws {
        let inbox = PassageInbox()
        inbox.open("episode.42")
        XCTAssertNil(inbox.opened)
        inbox.open(PassageReminders.prefix + "42")
        XCTAssertEqual(inbox.opened, "42")
        for name in ["userNotificationCenter:didReceiveNotificationResponse:withCompletionHandler:", "userNotificationCenter:willPresentNotification:withCompletionHandler:"] {
            XCTAssertTrue(inbox.responds(to: Selector((name))))
        }
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("YourPods/YourPods/Services/PassageReminders.swift")
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("UNNotificationResponse) async"))
    }
}
