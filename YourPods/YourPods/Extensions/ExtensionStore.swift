import Foundation
import Observation

/// Les extensions installées et les listes d'où elles viennent, pour l'écran.
@MainActor @Observable
final class ExtensionStore {
    static let shared = ExtensionStore()
    static let checkInterval: TimeInterval = 24 * 3600

    private(set) var state: ExtensionLibrary.State
    private(set) var catalogs: [URL: ExtensionList] = [:]
    private(set) var errors: [URL: String] = [:]
    private(set) var isChecking = false

    @ObservationIgnored let library: ExtensionLibrary
    @ObservationIgnored private let session: URLSession

    init(library: ExtensionLibrary = .shared, session: URLSession = ExtensionRunner.session) {
        self.library = library
        self.session = session
        state = library.state
    }

    var installed: [InstalledExtension] { state.installed }
    var lists: [URL] { state.lists }

    func installed(_ id: String) -> InstalledExtension? { state.installed.first { $0.id == id } }

    /// La nouvelle version d'une extension qui demande des sites de plus : elle attend un accord.
    func update(for held: InstalledExtension) -> SourceExtension? {
        catalogs[held.list]?.extensions.first { $0.id == held.id && $0.version > held.info.version }
    }

    // MARK: - Listes

    /// Relit les listes et met à jour ce qui est installé. Sans `force`, au plus une fois par jour.
    func check(force: Bool = false, now: Date = .now) async {
        guard !isChecking else { return }
        if !force, let last = state.lastCheck, now.timeIntervalSince(last) < Self.checkInterval { return }
        if !force, state.installed.isEmpty { return }
        isChecking = true
        defer { isChecking = false }
        for list in state.lists {
            do {
                catalogs[list] = try await load(list)
                errors[list] = nil
            } catch { errors[list] = error.localizedDescription }
        }
        for held in state.installed {
            // Une mise à jour qui ne demande aucun site de plus se fait toute seule.
            guard let new = update(for: held), Set(new.domains).isSubset(of: held.info.domains) else { continue }
            do { try await install(new, from: held.list) } catch { errors[held.list] = error.localizedDescription }
        }
        if errors.isEmpty {
            state.lastCheck = now
            try? library.save(state)
        }
    }

    func addList(_ address: String) async throws {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), url.scheme?.lowercased() == "https", url.host != nil else { throw ExtensionError.notAList }
        let list = try await load(url)
        catalogs[url] = list
        guard !state.lists.contains(url) else { return }
        try change { $0.lists.append(url) }
    }

    /// Retire une liste. Ce qui en vient reste installé, mais ne se met plus à jour.
    func removeList(_ url: URL) throws {
        try change { $0.lists.removeAll { $0 == url } }
        catalogs[url] = nil
        errors[url] = nil
    }

    // MARK: - Extensions

    func install(_ info: SourceExtension, from list: URL) async throws {
        // Une liste ne peut pas remplacer l'extension d'une autre.
        if let held = installed(info.id), held.list != list { throw ExtensionError.damaged }
        guard info.isValid, let address = URL(string: info.script, relativeTo: list)?.absoluteURL,
              address.scheme == "https", address.host == list.host else { throw ExtensionError.damaged }
        try library.saveScript(try await data(at: address), for: info)
        try change { state in
            if let index = state.installed.firstIndex(where: { $0.id == info.id }) { state.installed[index].info = info }
            else { state.installed.append(InstalledExtension(info: info, list: list)) }
        }
    }

    func remove(_ id: String) throws {
        try change { $0.installed.removeAll { $0.id == id } }
        library.removeScript(of: id)
    }

    func setEnabled(_ enabled: Bool, for id: String) {
        try? change { state in
            guard let index = state.installed.firstIndex(where: { $0.id == id }) else { return }
            state.installed[index].isEnabled = enabled
        }
    }

    private func change(_ edit: (inout ExtensionLibrary.State) -> Void) throws {
        var new = state
        edit(&new)
        try library.save(new)
        state = new
    }

    // MARK: - Réseau

    private func load(_ url: URL) async throws -> ExtensionList { try ExtensionList.decoded(try await data(at: url)) }

    private func data(at url: URL) async throws -> Data {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.applyYourPodsUserAgent()
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) { throw RSSError.httpError(http.statusCode) }
        return data
    }
}
