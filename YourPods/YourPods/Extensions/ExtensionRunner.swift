import CryptoKit
import Foundation
import JavaScriptCore

/// Fait tourner le script d'une extension.
///
/// Le script n'a que le langage : ni fichiers, ni réglages, ni bibliothèque, ni mots de passe. Pour le réseau il n'a que
/// `get`, que l'app exécute à sa place, sans cookies, et seulement vers les sites que l'extension a déclarés.
///
/// Il définit `search(query, page, recent)`, `book(id)` et, s'il a des rayons, `categories()` et `browse(category, page, recent)`.
struct ExtensionRunner: Sendable {
    struct Category: Codable, Equatable, Identifiable, Sendable {
        let id, name: String
    }

    struct Item: Codable, Equatable, Sendable {
        /// Ce que `book` saura retrouver, ou bien l'adresse d'un flux ou d'un livre que l'app sait déjà lire.
        var id: String?
        var feed: String?
        let title: String
        var author, description, cover: String?
        var duration: Double?
    }

    struct Page: Codable, Equatable, Sendable {
        let items: [Item]
        var more: Bool?
    }

    struct Book: Codable, Equatable, Sendable {
        struct Chapter: Codable, Equatable, Sendable {
            let title, url: String
            var duration: Double?
        }
        var title, author, description, cover, page: String?
        /// Le jour de parution : « 2026-12-22 ».
        var date: String?
        var chapters: [Chapter]?
        /// Le livre est un objet d'Internet Archive : l'app sait en trouver les chapitres.
        var archive: String?
        /// Pourquoi le livre ne peut pas s'écouter ici.
        var unavailable: String?
    }

    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        return URLSession(configuration: configuration)
    }()

    let info: SourceExtension
    let script: String
    var session: URLSession = Self.session
    var timeLimit: TimeInterval = 60
    var cache: URL = .cachesDirectory.appendingPathComponent("Extensions", isDirectory: true)

    func search(_ query: String, page: Int = 1, recent: Bool = false) async throws -> Page {
        try await call("search", [query, page, recent])
    }

    func browse(_ category: String, page: Int = 1, recent: Bool = false) async throws -> Page {
        try await call("browse", [category, page, recent])
    }

    func book(_ id: String) async throws -> Book { try await call("book", [id]) }
    func categories() async throws -> [Category] { try await call("categories", [], fallback: "[]") }

    // MARK: - Appel

    /// `arguments` : des textes, des nombres et des booléens. `fallback` : la réponse, en JSON, d'un script sans cette fonction.
    private func call<Answer: Decodable & Sendable>(_ function: String, _ arguments: [any Sendable], fallback: String? = nil) async throws -> Answer {
        let deadline = Date(timeIntervalSinceNow: timeLimit)
        let json: String = try await withCheckedThrowingContinuation { continuation in
            let answer = Once(continuation)
            // Un fil à part : `get` bloque le script le temps de la réponse, ce qui garde les scripts très simples.
            DispatchQueue(label: "sillon.extension.\(info.id)", qos: .userInitiated).async {
                answer.resume(with: Result { try run(function, arguments, fallback: fallback, deadline: deadline) })
            }
            // ponytail: un script qui boucle sans fin garde son fil jusqu'à la fermeture de l'app ; JavaScriptCore n'a pas de
            // limite de temps publique. À revoir si des listes d'inconnus deviennent courantes.
            DispatchQueue.global().asyncAfter(deadline: .now() + timeLimit) { answer.resume(with: .failure(ExtensionError.timeout)) }
        }
        do { return try JSONDecoder().decode(Answer.self, from: Data(json.utf8)) }
        catch { throw ExtensionError.script(Self.unreadable) }
    }

    private static var unreadable: String {
        String(localized: "extensions.error.unreadable", defaultValue: "The site has changed, and the extension can no longer read it.",
               comment: "Error when an extension returns something the app cannot use.")
    }

    private func run(_ function: String, _ arguments: [any Sendable], fallback: String?, deadline: Date) throws -> String {
        guard let context = JSContext() else { throw ExtensionError.script(Self.unreadable) }
        let network = Network(runner: self, deadline: deadline)
        let get: @convention(block) (String, JSValue) -> String? = { address, options in
            do {
                let days = options.isObject ? options.forProperty("days")?.toDouble() ?? 0 : 0
                return try network.text(at: address, keptFor: days.isFinite ? days * 86_400 : 0)
            } catch {
                network.failure = error
                JSContext.current()?.exception = JSValue(newErrorFromMessage: error.localizedDescription, in: JSContext.current())
                return nil
            }
        }
        context.setObject(get, forKeyedSubscript: "get" as NSString)
        context.evaluateScript(Self.prelude)
        context.evaluateScript(script)
        try check(context, network)
        guard let body = context.evaluateScript("typeof \(function) === 'function' ? \(function) : undefined"), body.isObject else {
            if let fallback { return fallback }
            throw ExtensionError.script(Self.unreadable)
        }
        let result = body.call(withArguments: arguments)
        try check(context, network)
        guard let result, let json = context.objectForKeyedSubscript("JSON")?.invokeMethod("stringify", withArguments: [result]), json.isString,
              let text = json.toString() else { throw ExtensionError.script(Self.unreadable) }
        return text
    }

    private func check(_ context: JSContext, _ network: Network) throws {
        guard context.exception != nil else { return }
        throw network.failure ?? ExtensionError.script(Self.unreadable)
    }

    /// Ce que les scripts ont en plus du langage : de quoi lire une page sans navigateur.
    static let prelude = #"""
    const all = (s, pattern) => Array.from((s || "").matchAll(pattern));
    const find = (s, pattern) => { const m = pattern.exec(s || ""); return m ? m[1] : null; };
    const text = (() => {
      const names = { amp: "&", lt: "<", gt: ">", quot: '"', apos: "'", nbsp: " ", laquo: "«", raquo: "»", hellip: "…",
        ndash: "–", mdash: "—", lsquo: "‘", rsquo: "’", ldquo: "“", rdquo: "”", deg: "°", euro: "€", copy: "©",
        oelig: "œ", OElig: "Œ", aelig: "æ", AElig: "Æ", szlig: "ß" };
      const marks = { grave: "\u0300", acute: "\u0301", circ: "\u0302", tilde: "\u0303", uml: "\u0308", cedil: "\u0327" };
      const one = (whole, name) => {
        if (name[0] === "#") {
          const code = /^#x/i.test(name) ? parseInt(name.slice(2), 16) : parseInt(name.slice(1), 10);
          return code > 0 && code < 0x110000 ? String.fromCodePoint(code) : "";
        }
        if (names[name]) return names[name];
        const m = /^([A-Za-z])(grave|acute|circ|tilde|uml|cedil)$/.exec(name);
        return m ? (m[1] + marks[m[2]]).normalize("NFC") : whole;
      };
      return (html) => html == null ? null : html
        .replace(/<(script|style)[\s\S]*?<\/\1>/gi, "").replace(/<br\s*\/?>|<\/p>/gi, "\n").replace(/<[^>]*>/g, "")
        .replace(/&(#x?[0-9a-f]+|\w+);/gi, one)
        .replace(/[ \t\r\u00a0]+/g, " ").replace(/ ?\n ?/g, "\n").replace(/\n{3,}/g, "\n\n").trim();
    })();
    """#
}

/// Répond une seule fois, au premier arrivé du script et du délai.
// Concurrency-safety: son seul état est protégé par `lock`.
private final class Once<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    init(_ continuation: CheckedContinuation<Value, Error>) { self.continuation = continuation }

    func resume(with result: Result<Value, Error>) {
        let waiting = lock.withLock { defer { continuation = nil }; return continuation }
        waiting?.resume(with: result)
    }
}

/// Les requêtes d'un appel. Tout se passe sur le fil du script.
private final class Network {
    private static let maximumSize = 20_000_000
    private let runner: ExtensionRunner
    private let deadline: Date
    var failure: Error?

    init(runner: ExtensionRunner, deadline: Date) { self.runner = runner; self.deadline = deadline }

    func text(at address: String, keptFor lifetime: TimeInterval) throws -> String {
        guard let url = URL(string: address), runner.info.allows(url) else {
            throw ExtensionError.forbidden(URL(string: address)?.host ?? address)
        }
        let name = SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        let kept = runner.cache.appendingPathComponent(runner.info.id, isDirectory: true).appendingPathComponent(name)
        if lifetime > 0, let date = try? FileManager.default.attributesOfItem(atPath: kept.path)[.modificationDate] as? Date,
           Date().timeIntervalSince(date) < lifetime, let text = try? String(contentsOf: kept, encoding: .utf8) { return text }

        let text = try load(url)
        if lifetime > 0 {
            try? FileManager.default.createDirectory(at: kept.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(text.utf8).write(to: kept, options: .atomic)
        }
        return text
    }

    private func load(_ url: URL) throws -> String {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else { throw ExtensionError.timeout }
        var request = URLRequest(url: url, timeoutInterval: min(30, remaining))
        request.httpShouldHandleCookies = false
        request.applyYourPodsUserAgent()

        let box = Box()
        let done = DispatchSemaphore(value: 0)
        let task = runner.session.dataTask(with: request) { data, response, error in
            box.answer = (data, response, error)
            done.signal()
        }
        let guardian = RedirectGuard(domains: runner.info.domains)
        task.delegate = guardian
        task.resume()
        guard done.wait(timeout: .now() + remaining) == .success else { task.cancel(); throw ExtensionError.timeout }

        let (data, response, error) = box.answer
        if let host = guardian.refusedHost { throw ExtensionError.forbidden(host) }
        if let error { throw error }
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) { throw RSSError.httpError(http.statusCode) }
        guard let data, data.count <= Self.maximumSize,
              let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252) else {
            throw URLError(.cannotDecodeContentData)
        }
        return text
    }

    // Concurrency-safety: écrite avant `signal()`, lue après `wait()` ; jamais les deux à la fois.
    private final class Box: @unchecked Sendable {
        var answer: (Data?, URLResponse?, Error?) = (nil, nil, nil)
    }
}

/// Un site déclaré ne peut pas renvoyer le script vers un site qui ne l'est pas.
// Concurrency-safety: `domains` ne change pas, `refused` est protégé par `lock`.
final class RedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let domains: [String]
    private let lock = NSLock()
    private var refused: String?
    var refusedHost: String? { lock.withLock { refused } }

    init(domains: [String]) { self.domains = domains }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        if let url = request.url, SourceExtension.allows(url, domains: domains) { return completionHandler(request) }
        lock.withLock { refused = request.url?.host ?? "?" }
        completionHandler(nil)
    }
}
