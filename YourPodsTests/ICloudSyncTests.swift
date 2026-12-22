import CloudKit
import XCTest
@testable import YourPods

/// La synchro iCloud, vue par deux appareils qui partagent la même base.
final class ICloudSyncTests: XCTestCase {
    /// Un iCloud en mémoire : un journal, et des jetons qui en marquent la position.
    private actor FakeCloud: ICloudRecords {
        private var log: [ICloudItem] = []
        private var refusal: (any Error)?
        private(set) var saves = 0
        private var generation = 0

        func changes(since token: Data?) throws -> ICloudChanges {
            if let refusal { throw refusal }
            let known = token.map { String(decoding: $0, as: UTF8.self).split(separator: ":").compactMap { Int($0) } }
            let isReset = known != nil && known?.first != generation
            let start = isReset ? 0 : known?.last ?? 0
            var latest: [String: ICloudItem] = [:]
            for item in log[start...] { latest[item.name] = item }
            return ICloudChanges(items: Array(latest.values), token: Data("\(generation):\(log.count)".utf8), isReset: isReset)
        }

        func save(_ items: [ICloudItem]) throws {
            if let refusal { throw refusal }
            saves += 1
            log += items
        }

        func refuse(with error: (any Error)?) { refusal = error }
        func forgetTokens() { generation += 1 }
    }

    private final class Clock: @unchecked Sendable { var time = 1_800_000_000 }

    private let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
    private let cloud = FakeCloud()
    private let clock = Clock()

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func device(_ name: String) -> ICloudServer {
        ICloudServer(records: cloud, file: folder.appending(path: "\(name).json"),
                     now: { [clock] in Date(timeIntervalSince1970: TimeInterval(clock.time)) })
    }

    private func body(_ value: Any) throws -> Data { try JSONSerialization.data(withJSONObject: value) }

    private func subscribe(_ device: ICloudServer, add: [String] = [], remove: [String] = []) async throws {
        _ = try await device.answer(path: "/index.php/apps/gpoddersync/subscription_change/create", since: 0, body: body(["add": add, "remove": remove]))
    }

    private func read(_ device: ICloudServer, _ path: String, since: Int) async throws -> [String: Any] {
        let data = try await device.answer(path: "/index.php/apps/gpoddersync/" + path, since: since, body: Data())
        return try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(data)) as? [String: Any])
    }

    private func subscriptions(_ device: ICloudServer, since: Int = 0) async throws -> (add: [String], remove: [String], mark: Int) {
        let answer = try await read(device, "subscriptions", since: since)
        return (answer["add"] as? [String] ?? [], answer["remove"] as? [String] ?? [], answer["timestamp"] as? Int ?? 0)
    }

    private func listen(_ device: ICloudServer, episode: String = "https://a.fr/1.mp3", at position: Int, time: Int, verb: String = "play") async throws {
        let action = EpisodeAction(podcast: "https://a.fr/flux", episode: episode, guid: "g", action: verb, timestamp: time,
                                   position: position, started: 0, total: 3600, device: "x")
        _ = try await device.answer(path: "/index.php/apps/gpoddersync/episode_action/create", since: 0, body: body([action.toUploadJSON()]))
    }

    private func positions(_ device: ICloudServer, since: Int = 0) async throws -> (positions: [Int], mark: Int) {
        let answer = try await read(device, "episode_action", since: since)
        let actions = (answer["actions"] as? [[String: Any]] ?? []).compactMap { EpisodeAction.from(json: $0) }
        return (actions.compactMap(\.position).sorted(), answer["timestamp"] as? Int ?? 0)
    }

    func test_aSubscriptionAndItsRemoval_reachTheOtherDevice() async throws {
        let iPhone = device("iphone"), iPad = device("ipad")
        try await subscribe(iPhone, add: ["https://a.fr/flux", "https://b.fr/flux"])
        let first = try await subscriptions(iPad)
        XCTAssertEqual(first.add, ["https://a.fr/flux", "https://b.fr/flux"])
        clock.time += 10
        try await subscribe(iPhone, remove: ["https://a.fr/flux"])
        let second = try await subscriptions(iPad, since: first.mark)
        XCTAssertEqual(second.add, []); XCTAssertEqual(second.remove, ["https://a.fr/flux"])
        let third = try await subscriptions(iPad, since: second.mark)
        XCTAssertEqual(third.add + third.remove, [], "rien de neuf")
        let new = try await subscriptions(device("nouveau"))
        XCTAssertEqual(new.add, ["https://b.fr/flux"]); XCTAssertEqual(new.remove, [])
    }

    func test_theMostRecentPositionWins_whateverTheOrderItArrives() async throws {
        let iPhone = device("iphone"), iPad = device("ipad")
        try await listen(iPad, at: 900, time: 1_799_999_000)
        // L'iPhone était hors connexion : son écoute, plus ancienne, arrive après.
        try await listen(iPhone, at: 300, time: 1_799_998_000)
        let phone = try await positions(iPhone), pad = try await positions(iPad)
        XCTAssertEqual(phone.positions, [900]); XCTAssertEqual(pad.positions, [900])
        clock.time += 5
        try await listen(iPhone, at: 1200, time: 1_799_999_500)
        let next = try await positions(iPad, since: pad.mark)
        XCTAssertEqual(next.positions, [1200])
    }

    func test_twoChangesInTheSameSecond_areBothSeen() async throws {
        let iPhone = device("iphone"), iPad = device("ipad")
        try await listen(iPhone, episode: "https://a.fr/1.mp3", at: 10, time: 100)
        let first = try await positions(iPad)
        try await listen(iPhone, episode: "https://a.fr/2.mp3", at: 20, time: 100)
        let second = try await positions(iPad, since: first.mark)
        XCTAssertEqual(second.positions, [20])
    }

    func test_nothingIsRememberedAsSent_whenICloudRefuses() async throws {
        let iPhone = device("iphone")
        await cloud.refuse(with: ICloudSync.Failure.full)
        do { try await subscribe(iPhone, add: ["https://a.fr/flux"]); XCTFail("envoi annoncé réussi") }
        catch { XCTAssertEqual(error as? ICloudSync.Failure, .full) }
        await cloud.refuse(with: nil)
        try await subscribe(iPhone, add: ["https://a.fr/flux"])
        let other = try await subscriptions(device("ipad"))
        XCTAssertEqual(other.add, ["https://a.fr/flux"])
    }

    func test_whatICloudAlreadyHas_isNotSentAgain() async throws {
        let iPhone = device("iphone")
        try await subscribe(iPhone, add: ["https://a.fr/flux"])
        try await subscribe(iPhone, add: ["https://a.fr/flux"])
        let saves = await cloud.saves
        XCTAssertEqual(saves, 1)
    }

    func test_theCopyOnTheDevice_survivesARelaunch_andAnExpiredToken() async throws {
        try await subscribe(device("iphone"), add: ["https://a.fr/flux"])
        let mark = try await subscriptions(device("iphone")).mark
        let unchanged = try await subscriptions(device("iphone"), since: mark)
        XCTAssertEqual(unchanged.add, [])
        await cloud.forgetTokens()
        clock.time += 60
        let reread = try await subscriptions(device("iphone"), since: mark)
        XCTAssertEqual(reread.add, ["https://a.fr/flux"])
    }

    func test_theCloudKitRecord_keepsEverything_andHidesTheValue() throws {
        let item = ICloudItem.subscription("https://a.fr/flux", isPresent: false, date: 42)
        let record = CloudKitRecords.record(item)
        XCTAssertEqual(CloudKitRecords.item(record), item)
        XCTAssertNil(record["valeur"], "l'adresse n'est pas dans un champ lisible")
        XCTAssertFalse(record.recordID.recordName.contains("a.fr"))
    }

    // MARK: - À travers le client gPodder de l'app

    private func client() -> GPodderClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ICloudSyncProtocol.self]
        return ICloudSync.form(deviceID: "sillon-test").makeClient(session: URLSession(configuration: configuration))
    }

    func test_theAppsOwnClient_speaksToICloud() async throws {
        ICloudSyncProtocol.server = device("iphone")
        defer { ICloudSyncProtocol.server = .live }
        let client = client()
        _ = try await client.pushSubscriptions(add: ["https://a.fr/flux"], remove: [], deviceId: "sillon-test")
        _ = try await client.uploadEpisodeActions([EpisodeAction(podcast: "https://a.fr/flux", episode: "https://a.fr/1.mp3", guid: "g", action: "play",
                                                                 timestamp: 1_799_999_000, position: 77, started: 0, total: 100, device: "sillon-test")])
        ICloudSyncProtocol.server = device("ipad")
        let delta = try await client.pullSubscriptionChanges(deviceId: "sillon-test", since: 0)
        XCTAssertEqual(delta.add, ["https://a.fr/flux"]); XCTAssertGreaterThan(delta.timestamp, 0)
        let page = try await client.getEpisodeActionsPage(since: 0)
        XCTAssertEqual(page.actions.map(\.position), [77]); XCTAssertEqual(page.actions.first?.timestamp, 1_799_999_000)
        XCTAssertEqual(page.actions.first?.guid, "g")
    }

    func test_theReasonOfAFailure_isReadable() async throws {
        ICloudSyncProtocol.server = device("iphone")
        defer { ICloudSyncProtocol.server = .live }
        await cloud.refuse(with: ICloudSync.Failure.noAccount)
        do { _ = try await client().pullSubscriptionChanges(deviceId: "x", since: 0); XCTFail("réussi") }
        catch { XCTAssertEqual(error.localizedDescription, ICloudSync.Failure.noAccount.errorDescription) }
    }

    /// Avec le droit iCloud, SwiftData y mettrait la bibliothèque de lui-même, et l'app ne s'ouvrirait plus.
    func test_theLibraryNeverGoesToCloudKitOnItsOwn() throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appending(path: "YourPods/YourPods")
        var seen = 0
        for case let file as URL in try XCTUnwrap(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)) where file.pathExtension == "swift" {
            for line in try String(contentsOf: file, encoding: .utf8).split(separator: "\n") where line.contains("ModelConfiguration(") {
                seen += 1
                XCTAssertTrue(line.contains("cloudKitDatabase: .none"), "\(file.lastPathComponent): \(line)")
            }
        }
        XCTAssertEqual(seen, 3)
    }

    @MainActor func test_theICloudProfile_isNotAVault_norANextcloudServer() {
        let profile = ICloudSync.form(deviceID: "x").makeProfile()
        XCTAssertTrue(profile.isICloud); XCTAssertFalse(profile.isLocal); XCTAssertFalse(profile.isNextcloudLike)
        XCTAssertEqual(profile.name, "iCloud")
        XCTAssertFalse(ServerProfile(name: "x").isNextcloudLike && ServerProfile(name: "x").isICloud)
        XCTAssertNotEqual(ICloudSync.newDeviceID(), ICloudSync.newDeviceID())
    }
}
