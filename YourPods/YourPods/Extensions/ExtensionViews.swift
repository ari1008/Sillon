import SwiftUI

extension LocalizedStringResource {
    static let extensionsTitle = LocalizedStringResource("extensions.title", defaultValue: "Extensions",
                                                         comment: "Title of the screen that installs extensions, small scripts that let the app read a site.")
    static let extensionsInstall = LocalizedStringResource("extensions.install", defaultValue: "Install", comment: "Button that installs an extension.")
    static let extensionsUpdate = LocalizedStringResource("extensions.update", defaultValue: "Update", comment: "Button that updates an extension.")
}

/// Installer, mettre à jour et retirer des extensions ; ajouter la liste de quelqu'un d'autre.
struct ExtensionListView: View {
    @State private var store = ExtensionStore.shared
    @State private var proposal: Proposal?
    @State private var isInstalling: String?
    @State private var isAddingList = false
    @State private var address = ""
    @State private var error: String?

    private struct Proposal: Identifiable {
        let info: SourceExtension
        let list: URL
        var id: String { info.id }
    }

    var body: some View {
        List {
            if !store.installed.isEmpty {
                Section {
                    ForEach(store.installed) { held in
                        row(held.info) {
                            if let new = store.update(for: held) {
                                Button { proposal = Proposal(info: new, list: held.list) } label: { Text(.extensionsUpdate) }
                            }
                        }
                    }
                    .onDelete { offsets in
                        for id in offsets.map({ store.installed[$0].id }) { attempt { try store.remove(id) } }
                    }
                } header: {
                    Text(LocalizedStringResource("extensions.installed", defaultValue: "Installed", comment: "Heading above the installed extensions."))
                }
            }
            ForEach(store.lists, id: \.self) { list in
                Section {
                    if let message = store.errors[list] {
                        Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                    }
                    ForEach(store.catalogs[list]?.extensions.filter { store.installed($0.id) == nil } ?? []) { info in
                        row(info) {
                            Button { proposal = Proposal(info: info, list: list) } label: {
                                if isInstalling == info.id { ProgressView() } else { Text(.extensionsInstall) }
                            }
                            .disabled(isInstalling != nil)
                        }
                    }
                    if list != ExtensionList.official {
                        Button(role: .destructive) { attempt { try store.removeList(list) } } label: {
                            Text(LocalizedStringResource("extensions.list.remove", defaultValue: "Remove This List",
                                                         comment: "Button that removes a list of extensions added by the user."))
                        }
                    }
                } header: {
                    HStack {
                        Text(verbatim: store.catalogs[list]?.name ?? list.host ?? "")
                        if store.isChecking { ProgressView().controlSize(.mini) }
                    }
                }
            }
            Section {
                Button { isAddingList = true } label: {
                    Label { Text(LocalizedStringResource("extensions.list.add", defaultValue: "Add a List", comment: "Button that adds the address of a list of extensions.")) }
                    icon: { Image(systemName: "plus") }
                }
            } footer: {
                Text(LocalizedStringResource("extensions.footer", defaultValue: "An extension can only contact the sites it declares. It sees neither your library nor your passwords.",
                                             comment: "Explains what an extension can and cannot do."))
            }
        }
        .miniPlayerScrollInset()
        .navigationTitle(Text(.extensionsTitle))
        .refreshable { await store.check(force: true) }
        .task { await store.check(force: true) }
        .alert(Text(verbatim: proposal?.info.name ?? ""), isPresented: Binding(get: { proposal != nil }, set: { if !$0 { proposal = nil } }), presenting: proposal) { asked in
            Button { install(asked) } label: { Text(store.installed(asked.id) == nil ? .extensionsInstall : .extensionsUpdate) }
            Button("Cancel", role: .cancel) {}
        } message: { asked in
            Text(LocalizedStringResource("extensions.install.message", defaultValue: "This extension will contact: \(asked.info.domains.joined(separator: ", ")).",
                                         comment: "Asked before installing an extension. The placeholder is the list of sites it may contact."))
        }
        .alert(Text(LocalizedStringResource("extensions.list.add", defaultValue: "Add a List", comment: "Button that adds the address of a list of extensions.")), isPresented: $isAddingList) {
            TextField(text: $address) { Text(verbatim: "https://…/index.json") }
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                #endif
            Button("Add") {
                let typed = address
                address = ""
                Task { do { try await store.addList(typed) } catch { self.error = error.localizedDescription } }
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert(Text(verbatim: error ?? ""), isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        }
    }

    private func row(_ info: SourceExtension, @ViewBuilder action: () -> some View) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: info.name).font(.subheadline.bold())
                if let summary = info.summary { Text(verbatim: summary).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 8)
            action().buttonStyle(.bordered)
        }
    }

    private func install(_ asked: Proposal) {
        isInstalling = asked.id
        Task {
            defer { isInstalling = nil }
            do { try await store.install(asked.info, from: asked.list) } catch { self.error = error.localizedDescription }
        }
    }

    private func attempt(_ work: () throws -> Void) {
        do { try work() } catch { self.error = error.localizedDescription }
    }
}

/// Le contenu d'une extension : ses rayons, puis les livres d'un rayon ou d'une recherche, que l'on peut suivre.
struct ExtensionBrowseView: View {
    let info: SourceExtension
    var category: ExtensionRunner.Category?

    @State private var query = ""
    @State private var categories: [ExtensionRunner.Category] = []
    @State private var books: [PodcastSearchResult] = []
    @State private var nextPage = 1
    @State private var hasMore = true
    @State private var isLoading = false
    @State private var error: String?
    @State private var selected: PodcastSearchResult?

    private var asked: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var showsCategories: Bool { category == nil && asked.isEmpty }

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 16) {
                if showsCategories {
                    ForEach(categories) { item in
                        NavigationLink { ExtensionBrowseView(info: info, category: item) } label: {
                            HStack {
                                Text(verbatim: item.name)
                                Spacer()
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
                            }
                            .padding()
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .yourPodsGlass(role: .card, cornerRadius: 12)
                        .padding(.horizontal)
                    }
                } else if !books.isEmpty {
                    followButton
                    ResultsCard(results: books) { selected = $0 }
                }
                if isLoading {
                    ProgressView()
                } else if let error {
                    ContentUnavailableView {
                        Label(error, systemImage: "wifi.exclamationmark")
                    } actions: {
                        Button("Try Again") { Task { await load() } }
                    }
                } else if !showsCategories, books.isEmpty {
                    ContentUnavailableView.search(text: asked)
                } else if !showsCategories, hasMore {
                    Color.clear.frame(height: 1).onAppear { Task { await load() } }
                }
            }
            .padding(.vertical)
        }
        .miniPlayerScrollInset()
        .navigationTitle(Text(verbatim: category?.name ?? info.name))
        .modifier(SearchOnlyAtTop(isActive: category == nil, query: $query))
        .podcastPreview(selection: $selected)
        .task(id: asked) {
            if !asked.isEmpty {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
            } else if !books.isEmpty, category != nil { return }
            books = []
            nextPage = 1
            hasMore = true
            isLoading = false
            await load()
        }
    }

    private var followButton: some View {
        VStack(spacing: 6) {
            Button {
                let address = category.map { ExtensionAddress(extensionID: info.id, kind: .category, value: $0.id) }
                    ?? ExtensionAddress(extensionID: info.id, kind: .search, value: asked)
                selected = PodcastSearchResult(title: "\(category?.name ?? asked) – \(info.name)", feedUrl: address.url, artworkUrl: nil,
                                               author: info.name, genre: nil, description: nil, websiteUrl: nil)
            } label: {
                Label { Text(LocalizedStringResource("extensions.follow", defaultValue: "Follow New Books", comment: "Button that follows a category, an author or a search, so new books arrive in the library.")) }
                icon: { Image(systemName: "bell") }
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            Text(LocalizedStringResource("extensions.follow.footer", defaultValue: "New books arrive in your library like the episodes of a podcast, with notifications and automatic download if you turn them on.",
                                         comment: "Explains the button that follows a category, an author or a search."))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal)
    }

    private func load() async {
        guard !isLoading, showsCategories || hasMore else { return }
        let question = asked
        isLoading = true
        error = nil
        do {
            let runner = try ExtensionLibrary.shared.runner(for: info.id)
            if showsCategories {
                let found = try await runner.categories()
                guard question == asked, !Task.isCancelled else { return }
                categories = found
            } else {
                let page = if let category { try await runner.browse(category.id, page: nextPage) } else { try await runner.search(question, page: nextPage) }
                // Une réponse à une question que l'écran ne pose plus est jetée ; la nouvelle question gère l'état.
                guard question == asked, !Task.isCancelled else { return }
                let known = Set(books.map(\.feedUrl))
                let found = page.items.compactMap { $0.asSearchResult(from: runner.info) }.filter { !known.contains($0.feedUrl) }
                books += found
                hasMore = page.more == true && !found.isEmpty
                nextPage += 1
            }
        } catch {
            guard question == asked, !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
        isLoading = false
    }

    private struct SearchOnlyAtTop: ViewModifier {
        let isActive: Bool
        @Binding var query: String

        func body(content: Content) -> some View {
            if isActive {
                content.searchable(text: $query, prompt: Text(LocalizedStringResource("books.search.prompt", defaultValue: "Title or author",
                                                                                      comment: "Placeholder of the search field of an audiobook catalog.")))
            } else { content }
        }
    }
}
