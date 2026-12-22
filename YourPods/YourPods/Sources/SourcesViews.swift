import SwiftUI

/// La liste des sources, montrée tant que rien n'est cherché. L'interrupteur dit si la recherche interroge la source.
struct SourceListCard: View {
    @AppStorage(SourceSelection.storageKey) private var selection = SourceSelection()
    @State private var extensions = ExtensionStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(LocalizedStringResource("sources.title", defaultValue: "Sources",
                                         comment: "Title of the screen that lists the places podcasts and audiobooks come from."))
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal)
            VStack(spacing: 0) {
                ForEach(AudioSource.allCases) { source in
                    row(source)
                    Divider().padding(.leading, 68)
                }
                ForEach(extensions.installed) { held in
                    HStack(spacing: 12) {
                        NavigationLink { ExtensionBrowseView(info: held.info) } label: {
                            label(Text(verbatim: held.info.name), summary: Text(verbatim: held.info.summary ?? held.info.domains.joined(separator: ", ")),
                                  systemImage: "globe", browsable: true)
                        }
                        .buttonStyle(.plain)
                        Toggle(isOn: Binding(get: { held.isEnabled }, set: { extensions.setEnabled($0, for: held.id) })) { Text(verbatim: held.info.name) }
                            .labelsHidden()
                    }
                    .padding(.horizontal)
                    .padding(.vertical, 10)
                    Divider().padding(.leading, 68)
                }
                NavigationLink { ExtensionListView() } label: {
                    label(Text(.extensionsTitle),
                          summary: Text(LocalizedStringResource("extensions.summary", defaultValue: "Add sites like Audiocité in one tap",
                                                                comment: "One line under Extensions in the list of sources. Audiocité is the name of a site.")),
                          systemImage: "puzzlepiece.extension", browsable: true)
                }
                .buttonStyle(.plain)
                .padding(.horizontal)
                .padding(.vertical, 10)
            }
            .yourPodsGlass(role: .card, cornerRadius: 12)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal)
            Text(LocalizedStringResource("sources.footer", defaultValue: "Search looks in every source that is switched on.",
                                         comment: "Explains the switches in the list of sources."))
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal)
        }
        .task { await extensions.check() }
    }

    private func row(_ source: AudioSource) -> some View {
        HStack(spacing: 12) {
            switch source {
            case .podcasts:
                label(source, browsable: false)
            case .radios:
                NavigationLink { RadioView() } label: { label(source, browsable: true) }.buttonStyle(.plain)
            case .librivox:
                NavigationLink { LibriVoxBrowseView() } label: { label(source, browsable: true) }.buttonStyle(.plain)
            case .litterature:
                NavigationLink { BookSiteView() } label: { label(source, browsable: true) }.buttonStyle(.plain)
            case .files:
                NavigationLink { LocalFilesView() } label: { label(source, browsable: true) }.buttonStyle(.plain)
            }
            if source.isSearchable {
                Toggle(isOn: $selection[source]) { Text(source.title) }
                    .labelsHidden()
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
    }

    private func label(_ source: AudioSource, browsable: Bool) -> some View {
        label(Text(source.title), summary: Text(source.summary), systemImage: source.systemImage, browsable: browsable)
    }

    private func label(_ title: Text, summary: Text, systemImage: String, browsable: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.title3)
                .foregroundStyle(Color.accentColor)
                .frame(width: 40)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                title.font(.subheadline.bold())
                summary.font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if browsable {
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// Les réponses d'une recherche, une section par source.
struct SourceResultsList: View {
    let sections: [SourceResults]
    let onSelect: (PodcastSearchResult) -> Void

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 20) {
            ForEach(sections) { section in
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: section.title)
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                        .padding(.horizontal)
                    if let error = section.error {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal)
                    } else if section.results.isEmpty {
                        Text("No Results")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal)
                    } else {
                        ResultsCard(results: section.results, onSelect: onSelect)
                    }
                }
            }
        }
    }
}

/// Une carte de résultats : la ligne ouvre l'aperçu, le bouton à côté ajoute à la bibliothèque.
struct ResultsCard: View {
    let results: [PodcastSearchResult]
    let onSelect: (PodcastSearchResult) -> Void

    var body: some View {
        LazyVStack(spacing: 0) {
            ForEach(results) { result in
                SearchResultRow(result: result) { onSelect(result) }
                Divider().padding(.leading, 76)
            }
        }
        .yourPodsGlass(role: .card, cornerRadius: 12)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal)
    }
}

/// Le catalogue de LibriVox, les livres les plus écoutés d'abord.
struct LibriVoxBrowseView: View {
    @AppStorage("librivox.language") private var language = LibriVoxCatalog.Language.french
    @State private var query = ""
    @State private var books: [PodcastSearchResult] = []
    @State private var nextPage = 1
    @State private var hasMore = true
    @State private var isLoading = false
    @State private var error: String?
    @State private var selected: PodcastSearchResult?

    private struct Request: Equatable {
        var query: String
        var language: LibriVoxCatalog.Language
    }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 16) {
                if !books.isEmpty { ResultsCard(results: books) { selected = $0 } }
                if isLoading {
                    ProgressView()
                } else if let error {
                    ContentUnavailableView {
                        Label(error, systemImage: "wifi.exclamationmark")
                    } actions: {
                        Button("Try Again") { Task { await loadMore() } }
                    }
                } else if books.isEmpty {
                    ContentUnavailableView.search(text: query)
                } else if hasMore {
                    Color.clear.frame(height: 1)
                        .onAppear { Task { await loadMore() } }
                }
            }
            .padding(.vertical)
        }
        .miniPlayerScrollInset()
        .navigationTitle(Text(AudioSource.librivox.title))
        .searchable(text: $query, prompt: Text(LocalizedStringResource("books.search.prompt", defaultValue: "Title or author",
                                                                      comment: "Placeholder of the search field of an audiobook catalog.")))
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Picker(selection: $language) {
                        ForEach(LibriVoxCatalog.Language.allCases) { Text($0.title).tag($0) }
                    } label: {
                        Text("Language")
                    }
                } label: {
                    Label("Language", systemImage: "globe")
                }
            }
        }
        .podcastPreview(selection: $selected)
        .task(id: Request(query: query, language: language)) {
            if !books.isEmpty || !query.isEmpty {
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled else { return }
            }
            books = []
            nextPage = 1
            hasMore = true
            isLoading = false
            await loadMore()
        }
    }

    private func loadMore() async {
        guard hasMore, !isLoading else { return }
        let asked = Request(query: query, language: language)
        isLoading = true
        error = nil
        let outcome: Result<LibriVoxCatalog.Page, Error>
        do { outcome = .success(try await LibriVoxCatalog().books(matching: asked.query, language: asked.language, page: nextPage)) }
        catch { outcome = .failure(error) }
        // Une réponse à une question que l'écran ne pose plus est jetée ; la nouvelle question gère l'état.
        guard asked == Request(query: query, language: language), !Task.isCancelled else { return }
        isLoading = false
        switch outcome {
        case .success(let page):
            let known = Set(books.map(\.feedUrl))
            books += page.results.filter { !known.contains($0.feedUrl) }
            hasMore = page.hasMore
            nextPage += 1
        case .failure(let failure):
            error = failure.localizedDescription
        }
    }
}
