import SwiftUI
import WebKit

/// Littérature Audio, dans une page web : le site demande un geste humain avant de s'ouvrir et refuse les robots, donc l'app
/// n'y cherche rien d'elle-même. L'utilisateur choisit son livre et touche « Télécharger » ; l'app range ce qu'il reçoit.
struct BookSiteView: View {
    static let home = URL(string: "https://www.litteratureaudio.com/")!

    @Environment(PodcastManager.self) private var podcastManager
    @State private var site: BookSite
    @State private var selected: PodcastSearchResult?

    init(address: URL = BookSiteView.home) { _site = State(initialValue: BookSite(home: address)) }

    var body: some View {
        WebPage(view: site.view)
            .ignoresSafeArea(edges: .bottom)
            .safeAreaInset(edge: .top, spacing: 0) { status }
            .navigationTitle(Text(AudioSource.litterature.title))
            .inlineNavigationBarTitle()
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button { site.view.goBack() } label: { Label("Back", systemImage: "chevron.backward") }
                        .disabled(!site.canGoBack)
                    Button { site.view.reload() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                }
            }
            .podcastPreview(selection: $selected)
            .onAppear {
                site.onFiles = { files in
                    let added = try await podcastManager.addLocalBooks(files)
                    selected = added.first?.asSearchResult
                }
                site.open()
            }
    }

    @ViewBuilder private var status: some View {
        switch site.state {
        case .browsing:
            EmptyView()
        case .downloading(let progress):
            HStack(spacing: 12) {
                ProgressView(value: progress)
                Button("Cancel") { site.cancel() }
            }
            .padding()
            .background(.bar)
        case .adding:
            HStack(spacing: 12) {
                ProgressView()
                Text(LocalizedStringResource("bookSite.adding", defaultValue: "Adding the book…",
                                             comment: "Shown while a downloaded audiobook is being put in the library."))
            }
            .frame(maxWidth: .infinity)
            .padding()
            .background(.bar)
        case .failed(let message):
            HStack {
                Label(message, systemImage: "exclamationmark.triangle")
                Spacer()
                Button("OK") { site.dismissError() }
            }
            .font(.callout)
            .padding()
            .background(.bar)
        }
    }
}

private struct WebPage: UIViewRepresentable {
    let view: WKWebView
    func makeUIView(context: Context) -> WKWebView { view }
    func updateUIView(_ view: WKWebView, context: Context) {}
}

/// La page et ses téléchargements : un MP3, un M4B ou un ZIP part dans la bibliothèque au lieu de s'ouvrir.
@MainActor @Observable
final class BookSite: NSObject {
    enum State: Equatable { case browsing, downloading(Double), adding, failed(String) }

    private(set) var state = State.browsing
    private(set) var canGoBack = false
    @ObservationIgnored let view: WKWebView
    @ObservationIgnored var onFiles: ([URL]) async throws -> Void = { _ in }
    @ObservationIgnored private let home: URL
    @ObservationIgnored private var download: WKDownload?
    @ObservationIgnored private var folder: URL?
    @ObservationIgnored private var file: URL?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []

    init(home: URL) {
        self.home = home
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        view = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = true
        observations.append(view.observe(\.canGoBack) { [weak self] view, _ in
            MainActor.assumeIsolated { self?.canGoBack = view.canGoBack }
        })
    }

    func open() { if view.url == nil { view.load(URLRequest(url: home)) } }
    func dismissError() { state = .browsing }

    func cancel() {
        download?.cancel { _ in }
        finish(.browsing)
    }

    /// Ce que l'app sait ranger, d'après l'adresse ou le type annoncé.
    nonisolated static func isBook(address: URL?, type: String?) -> Bool {
        let known = LocalBookStore.audioExtensions.union(["zip"])
        if let last = address?.pathExtension.lowercased(), known.contains(last) { return true }
        guard let type = type?.lowercased() else { return false }
        return type.hasPrefix("audio/") || ["application/zip", "application/x-zip-compressed"].contains(type)
    }

    private func finish(_ next: State) {
        if let folder { try? FileManager.default.removeItem(at: folder) }
        folder = nil
        file = nil
        download = nil
        state = next
    }

    private func begin(_ download: WKDownload) {
        // Un livre à la fois : le second toucher ne remplace pas le téléchargement en cours.
        guard self.download == nil else { download.cancel { _ in }; return }
        self.download = download
        download.delegate = self
        state = .downloading(0)
        observations.append(download.progress.observe(\.fractionCompleted) { [weak self, weak download] progress, _ in
            let value = progress.fractionCompleted
            Task { @MainActor in
                guard let self, let download, self.download === download, case .downloading = self.state else { return }
                self.state = .downloading(value)
            }
        })
    }

    private func add() async {
        guard let folder, let file else { return finish(.browsing) }
        state = .adding
        do {
            var files = [file]
            if file.pathExtension.lowercased() == "zip" {
                files = try await Task.detached {
                    try ZipReader.extract(file, to: folder.appendingPathComponent("contenu")) {
                        LocalBookStore.audioExtensions.contains(($0 as NSString).pathExtension.lowercased())
                    }
                }.value
            }
            guard !files.isEmpty else { throw LocalBookStore.ImportError.noAudio }
            try await onFiles(files)
            finish(.browsing)
        } catch {
            finish(.failed(error.localizedDescription))
        }
    }
}

extension BookSite: WKNavigationDelegate, WKUIDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        if action.shouldPerformDownload { return .download }
        // Le lecteur de la page lit ses MP3 dans la page ; seul un lien touché devient un téléchargement.
        return action.navigationType == .linkActivated && Self.isBook(address: action.request.url, type: nil) ? .download : .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard response.isForMainFrame else { return .allow }
        return Self.isBook(address: nil, type: response.response.mimeType) || !response.canShowMIMEType ? .download : .allow
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { begin(download) }
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { begin(download) }

    /// Un lien qui demande une nouvelle fenêtre s'ouvre dans celle-ci.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        webView.load(action.request)
        return nil
    }
}

extension BookSite: WKDownloadDelegate {
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var name = (suggestedFilename as NSString).lastPathComponent
        // Un nom sans extension connue : le type annoncé dit ce que c'est.
        if !Self.isBook(address: URL(filePath: name), type: nil), Self.isBook(address: nil, type: response.mimeType) {
            name += response.mimeType?.contains("zip") == true ? ".zip" : ".mp3"
        }
        self.folder = folder
        let file = folder.appendingPathComponent(name)
        self.file = file
        return file
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard download === self.download else { return }
        Task { await add() }
    }

    func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
        guard download === self.download else { return }
        finish(.failed(error.localizedDescription))
    }
}
