import SwiftUI

/// Les catégories d'Apple Podcasts. Le numéro est celui qu'Apple leur donne.
enum PodcastCategory: Int, CaseIterable, Identifiable, Sendable {
    case arts = 1301
    case business = 1321
    case comedy = 1303
    case education = 1304
    case fiction = 1483
    case government = 1511
    case health = 1512
    case history = 1487
    case kids = 1305
    case leisure = 1502
    case music = 1310
    case news = 1489
    case religion = 1314
    case science = 1533
    case society = 1324
    case sports = 1545
    case technology = 1318
    case trueCrime = 1488
    case tv = 1309

    var id: Int { rawValue }

    var title: LocalizedStringResource {
        switch self {
        case .arts: LocalizedStringResource("category.arts", defaultValue: "Arts", comment: "Name of a podcast category, as in Apple Podcasts.")
        case .business: LocalizedStringResource("category.business", defaultValue: "Business", comment: "Name of a podcast category, as in Apple Podcasts.")
        case .comedy: LocalizedStringResource("category.comedy", defaultValue: "Comedy", comment: "Name of a podcast category, as in Apple Podcasts.")
        case .education: LocalizedStringResource("category.education", defaultValue: "Education", comment: "Name of a podcast category, as in Apple Podcasts.")
        case .fiction: LocalizedStringResource("category.fiction", defaultValue: "Fiction", comment: "Name of a podcast category, as in Apple Podcasts.")
        case .government: LocalizedStringResource("category.government", defaultValue: "Government", comment: "Name of a podcast category, as in Apple Podcasts.")
        case .health: LocalizedStringResource("category.health", defaultValue: "Health & Fitness", comment: "Name of a podcast category, as in Apple Podcasts.")
        case .history: LocalizedStringResource("category.history", defaultValue: "History", comment: "Name of a podcast category, as in Apple Podcasts.")
        case .kids: LocalizedStringResource("category.kids", defaultValue: "Kids & Family", comment: "Name of a podcast category, as in Apple Podcasts.")
        case .leisure: LocalizedStringResource("category.leisure", defaultValue: "Leisure", comment: "Name of a podcast category, as in Apple Podcasts.")
        case .music: LocalizedStringResource("category.music", defaultValue: "Music", comment: "Name of a podcast category, as in Apple Podcasts.")
        case .news: LocalizedStringResource("category.news", defaultValue: "News", comment: "Name of a podcast category, as in Apple Podcasts.")
        case .religion: LocalizedStringResource("category.religion", defaultValue: "Religion & Spirituality", comment: "Name of a podcast category, as in Apple Podcasts.")
        case .science: LocalizedStringResource("category.science", defaultValue: "Science", comment: "Name of a podcast category, as in Apple Podcasts.")
        case .society: LocalizedStringResource("category.society", defaultValue: "Society & Culture", comment: "Name of a podcast category, as in Apple Podcasts.")
        case .sports: LocalizedStringResource("category.sports", defaultValue: "Sports", comment: "Name of a podcast category, as in Apple Podcasts.")
        case .technology: LocalizedStringResource("category.technology", defaultValue: "Technology", comment: "Name of a podcast category, as in Apple Podcasts.")
        case .trueCrime: LocalizedStringResource("category.trueCrime", defaultValue: "True Crime", comment: "Name of a podcast category, as in Apple Podcasts.")
        case .tv: LocalizedStringResource("category.tv", defaultValue: "TV & Film", comment: "Name of a podcast category, as in Apple Podcasts.")
        }
    }

    var systemImage: String {
        switch self {
        case .arts: "paintpalette"
        case .business: "briefcase"
        case .comedy: "face.smiling"
        case .education: "graduationcap"
        case .fiction: "book.closed"
        case .government: "building.columns"
        case .health: "heart"
        case .history: "clock.arrow.circlepath"
        case .kids: "figure.2.and.child.holdinghands"
        case .leisure: "gamecontroller"
        case .music: "music.note"
        case .news: "newspaper"
        case .religion: "sparkles"
        case .science: "atom"
        case .society: "person.3"
        case .sports: "sportscourt"
        case .technology: "cpu"
        case .trueCrime: "magnifyingglass"
        case .tv: "film"
        }
    }
}

/// Les catégories, à faire défiler ; chacune ouvre son classement.
struct PodcastCategoriesSection: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(LocalizedStringResource("categories.title", defaultValue: "Categories", comment: "Heading above the podcast categories."))
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal)
            ScrollView(.horizontal, showsIndicators: false) {
                Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 8) {
                    ForEach(0..<2) { row in
                        GridRow {
                            ForEach(Array(stride(from: row, to: PodcastCategory.allCases.count, by: 2)), id: \.self) { index in
                                let category = PodcastCategory.allCases[index]
                                NavigationLink { PodcastCategoryView(category: category) } label: {
                                    Label { Text(category.title) } icon: { Image(systemName: category.systemImage) }
                                        .font(.subheadline)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 10)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .yourPodsGlass(role: .card, cornerRadius: 10)
                            }
                        }
                    }
                }
                .padding(.horizontal)
            }
        }
    }
}

/// Le classement d'une catégorie dans le pays de l'appareil.
struct PodcastCategoryView: View {
    let category: PodcastCategory

    @Environment(\.locale) private var locale
    @State private var shows: [PodcastSearchResult]?
    @State private var failed = false
    @State private var attempts = 0
    @State private var selected: PodcastSearchResult?

    var body: some View {
        ScrollView {
            if failed {
                ContentUnavailableView {
                    Label {
                        Text(LocalizedStringResource("topShows.failed", defaultValue: "Couldn’t load Top Shows.",
                                                     comment: "Message when Apple Top Shows could not be loaded. A Try Again button follows."))
                    } icon: { Image(systemName: "wifi.exclamationmark") }
                } actions: {
                    Button("Try Again") { attempts += 1 }
                }
            } else if let shows {
                if shows.isEmpty { ContentUnavailableView("No Results", systemImage: "magnifyingglass") }
                else { ResultsCard(results: shows) { selected = $0 }.padding(.vertical) }
            } else {
                ProgressView().padding()
            }
        }
        .miniPlayerScrollInset()
        .navigationTitle(Text(category.title))
        .podcastPreview(selection: $selected)
        .task(id: attempts) {
            guard shows == nil else { return }
            failed = false
            do {
                let chart = try await AppleTopShows.shared.load(region: locale.region?.identifier, category: category)
                try Task.checkCancellation()
                shows = chart.shows
            } catch is CancellationError {
                // L'écran a été quitté.
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}
