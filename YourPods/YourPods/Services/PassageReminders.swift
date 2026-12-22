import Foundation
import Observation
import UserNotifications
import WidgetKit

/// Les rappels des passages gardés. Le système garde lui-même la date : rien d'autre à enregistrer.
@MainActor
struct PassageReminders {
    nonisolated static let prefix = "passage."
    nonisolated static let enabledKey = "passageRemindersEnabled"

    protocol Center: Sendable {
        func add(_ request: UNNotificationRequest) async throws
        func pendingNotificationRequests() async -> [UNNotificationRequest]
        func removePendingNotificationRequests(withIdentifiers identifiers: [String])
        func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool
    }

    var center: any Center = UNUserNotificationCenter.current()

    func isAllowed() async -> Bool { (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false }

    /// Les dates prévues, par passage.
    func dates() async -> [String: Date] {
        var dates: [String: Date] = [:]
        for request in await center.pendingNotificationRequests() where request.identifier.hasPrefix(Self.prefix) {
            dates[String(request.identifier.dropFirst(Self.prefix.count))] = (request.trigger as? UNCalendarNotificationTrigger)?.nextTriggerDate()
        }
        return dates
    }

    /// Programme, déplace ou, sans date, retire le rappel de ce passage.
    func set(_ date: Date?, for passage: KeptPassage) async throws {
        guard let date else { return await remove([passage.id]) }
        let content = UNMutableNotificationContent()
        content.title = passage.episode.isEmpty ? passage.podcast : passage.episode
        content.body = passage.text
        content.sound = .default
        // La minute choisie est déjà passée : le rappel vient à la suivante, au lieu de se perdre.
        let day = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: max(date, .now.addingTimeInterval(60)))
        try await center.add(UNNotificationRequest(identifier: Self.prefix + passage.id, content: content,
                                                   trigger: UNCalendarNotificationTrigger(dateMatching: day, repeats: false)))
    }

    /// Hors du fil principal : le système fait attendre cet appel tant que sa demande d'autorisation est à l'écran.
    func remove(_ ids: [String]) async {
        let center = center
        await Task.detached { center.removePendingNotificationRequests(withIdentifiers: ids.map { Self.prefix + $0 }) }.value
    }

    func removeAll() async { await remove(Array(await dates().keys)) }

    /// Demain à la même heure, à la minute.
    static func suggestion(from now: Date = .now) -> Date {
        let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: now) ?? now.addingTimeInterval(86_400)
        return Calendar.current.dateInterval(of: .minute, for: tomorrow)?.start ?? tomorrow
    }
}

extension UNUserNotificationCenter: PassageReminders.Center {}

/// Le passage que l'on vient de toucher dans un rappel ou un widget, en attendant que l'app soit prête à le lire.
@Observable @MainActor
final class PassageInbox: NSObject, UNUserNotificationCenterDelegate {
    static let shared = PassageInbox()
    var opened: String?

    /// Avec une réponse explicite, et non `async` : UIKit la veut sur le fil principal et ferme l'app si elle vient d'ailleurs.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping @Sendable () -> Void) {
        let identifier = response.notification.request.identifier
        let chosen = response.actionIdentifier == UNNotificationDefaultActionIdentifier
        Task { @MainActor in
            if chosen { open(identifier) }
            completionHandler()
        }
    }

    func open(_ identifier: String) {
        guard identifier.hasPrefix(PassageReminders.prefix) else { return }
        opened = String(identifier.dropFirst(PassageReminders.prefix.count))
    }

    /// App ouverte, un rappel s'affiche ; les nouveaux épisodes restent discrets, comme avant.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping @Sendable (UNNotificationPresentationOptions) -> Void) {
        let isReminder = notification.request.identifier.hasPrefix(PassageReminders.prefix)
        Task { @MainActor in completionHandler(isReminder ? [.banner, .list, .sound] : []) }
    }
}

extension KeptPassage {
    /// Une note est un passage quand elle garde un extrait, en son ou en texte.
    init?(_ note: Annotation) {
        guard !note.isSoftDeleted, note.transcriptText?.isEmpty == false || note.transcriptStartSec != nil else { return nil }
        self.init(anyNote: note)
    }

    init(anyNote note: Annotation) {
        self.init(id: note.annotationId, text: note.transcriptText.flatMap { $0.isEmpty ? nil : $0 } ?? note.noteText, episode: note.episodeTitle ?? "",
                  podcast: note.podcastTitle ?? "", start: note.transcriptStartSec ?? note.timestampSec)
    }
}

extension AnnotationService {
    /// Donne au widget les passages du moment.
    func publishPassages() {
        if KeptPassages.write(getAllAnnotations().compactMap { KeptPassage($0) }) { WidgetCenter.shared.reloadTimelines(ofKind: KeptPassages.widgetKind) }
    }
}
