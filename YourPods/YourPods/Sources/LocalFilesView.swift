import SwiftUI
import UniformTypeIdentifiers

/// La source « Mes fichiers » : importer ses MP3 et M4B, et retrouver les livres déjà importés.
struct LocalFilesView: View {
    @Environment(PodcastManager.self) private var podcastManager
    @State private var books: [LocalBook] = []
    @State private var isChoosing = false
    @State private var isImporting = false
    @State private var error: String?
    @State private var selected: PodcastSearchResult?

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Button { isChoosing = true } label: {
                    HStack {
                        if isImporting { ProgressView().controlSize(.small) } else { Image(systemName: "square.and.arrow.down") }
                        Text(LocalizedStringResource("files.import", defaultValue: "Choose Files or a Folder",
                                                     comment: "Button that opens the file picker to import the user's own audiobook files."))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.borderedProminent)
                .disabled(isImporting)
                Text(LocalizedStringResource("files.help", defaultValue: "MP3, M4B, M4A, MP4, AAC, FLAC, WAV and other files without copy protection. Files chosen together become one book, in track order.",
                                             comment: "Explains which files can be imported as an audiobook, and how several files are grouped."))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal)
            if !books.isEmpty {
                ResultsCard(results: books.map(\.asSearchResult)) { selected = $0 }
            }
        }
        .contentMargins(.vertical, 16, for: .scrollContent)
        .miniPlayerScrollInset()
        .navigationTitle(Text(AudioSource.files.title))
        .fileImporter(isPresented: $isChoosing, allowedContentTypes: [.audiovisualContent, .folder], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): Task { await add(urls) }
            case .failure(let failure): error = failure.localizedDescription
            }
        }
        .podcastPreview(selection: $selected)
        .task(id: podcastManager.subscriptions.count) { books = LocalBookStore.shared.books() }
    }

    private func add(_ urls: [URL]) async {
        isImporting = true
        error = nil
        defer { isImporting = false }
        do {
            let added = try await podcastManager.addLocalBooks(urls)
            books = LocalBookStore.shared.books()
            selected = added.count == 1 ? added[0].asSearchResult : nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

extension PodcastManager {
    /// Copie les fichiers dans l'app, puis met chaque livre dans la bibliothèque.
    @discardableResult
    func addLocalBooks(_ urls: [URL], store: LocalBookStore = .shared) async throws -> [LocalBook] {
        let added = try await store.add(urls)
        for book in added {
            do { try await addSubscription(url: book.feedURL) } catch {
                store.remove(id: book.id)
                throw error
            }
        }
        return added
    }
}
