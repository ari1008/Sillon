import SwiftUI

/// Les radios : les favorites, puis celles du pays et du genre choisis, les plus écoutées d'abord.
struct RadioView: View {
    @AppStorage("radio.country") private var country = RadioView.homeCountry
    @State private var name = ""
    @State private var genre: RadioGenre?
    @State private var list = RadioList()
    @State private var countries: [String] = []

    /// La France pour qui lit l'app en français sans avoir réglé un autre pays francophone, sinon le pays de l'appareil.
    static var homeCountry: String { homeCountry(language: Locale.preferredLanguages.first, region: Locale.current.region?.identifier) }

    nonisolated static func homeCountry(language: String?, region: String?) -> String {
        let french = language.map { Locale(identifier: $0).language.languageCode == .french } ?? false
        if french { return region.flatMap { ["BE", "CH", "CA", "LU", "MC"].contains($0) ? $0 : nil } ?? "FR" }
        return region ?? ""
    }

    /// Toujours visible : c'est le premier geste sur cet écran.
    private static var searchPlacement: SearchFieldPlacement {
        #if os(iOS)
        .navigationBarDrawer(displayMode: .always)
        #else
        .automatic
        #endif
    }

    private var query: RadioDirectory.Query { .init(name: name, country: country, genre: genre) }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                if name.isEmpty, genre == nil, !RadioFavorites.shared.stations.isEmpty {
                    heading(Text(LocalizedStringResource("radio.favorites", defaultValue: "Favorites", comment: "Heading above the live radio stations the listener kept.")))
                    RadioCard(stations: RadioFavorites.shared.stations)
                }
                genres
                heading(Text(verbatim: Self.title(of: country)))
                RadioResults(list: list) { await list.more(query) }
            }
            .padding(.vertical)
        }
        .miniPlayerScrollInset()
        .navigationTitle(Text(AudioSource.radios.title))
        .searchable(text: $name, placement: Self.searchPlacement, prompt: Text(LocalizedStringResource("radio.search.prompt", defaultValue: "Name of a station", comment: "Placeholder of the search field of the live radio screen.")))
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Picker(selection: $country) {
                        ForEach(Array(Set([Self.homeCountry, ""])).sorted(by: >), id: \.self) { Text(verbatim: Self.title(of: $0)).tag($0) }
                        Divider()
                        ForEach(menuCountries, id: \.self) { Text(verbatim: Self.title(of: $0)).tag($0) }
                    } label: {
                        Text(LocalizedStringResource("radio.country", defaultValue: "Country", comment: "Label of the menu that picks the country of the live radio stations."))
                    }
                } label: {
                    Label { Text(LocalizedStringResource("radio.country", defaultValue: "Country", comment: "Label of the menu that picks the country of the live radio stations.")) } icon: { Image(systemName: "globe") }
                }
            }
        }
        .task(id: query) {
            if !name.isEmpty { try? await Task.sleep(for: .milliseconds(400)) }
            guard !Task.isCancelled else { return }
            await list.load(query)
        }
        .task { countries = (try? await RadioDirectory().countries()) ?? [] }
    }

    private func heading(_ text: Text) -> some View {
        text.font(.headline).accessibilityAddTraits(.isHeader).padding(.horizontal)
    }

    private var genres: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(RadioGenre.allCases) { kind in
                    let chosen = genre == kind
                    Button { genre = chosen ? nil : kind } label: {
                        Text(kind.title)
                            .font(.subheadline.weight(chosen ? .semibold : .regular))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .foregroundStyle(chosen ? Color.white : Color.primary)
                            .background(chosen ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(chosen ? .isSelected : [])
                }
            }
            .padding(.horizontal)
        }
    }

    /// Rangés par nom, sous le pays de l'auditeur. Le pays choisi reste dans le menu même quand la liste n'a pas pu se charger.
    private var menuCountries: [String] {
        Set(countries + [country]).subtracting(["", Self.homeCountry]).sorted { Self.title(of: $0).localizedStandardCompare(Self.title(of: $1)) == .orderedAscending }
    }

    static func title(of country: String) -> String {
        if country.isEmpty { return String(localized: "radio.world", defaultValue: "All Countries", comment: "Choice that shows live radio stations from the whole world.") }
        return Locale.current.localizedString(forRegionCode: country) ?? country
    }
}

/// Une liste de l'annuaire, page après page.
@Observable @MainActor
final class RadioList {
    private(set) var stations: [RadioStation] = []
    private(set) var isLoading = true
    private(set) var hasFailed = false
    private(set) var hasMore = false
    @ObservationIgnored private var page = 0
    @ObservationIgnored private var asked: RadioDirectory.Query?
    @ObservationIgnored private let directory: RadioDirectory

    init(directory: RadioDirectory = RadioDirectory()) { self.directory = directory }

    func load(_ query: RadioDirectory.Query) async {
        if asked == query, !stations.isEmpty { return }
        asked = query
        stations = []
        page = 0
        await fetch(query)
    }

    func more(_ query: RadioDirectory.Query) async {
        guard !isLoading, asked == query else { return }
        await fetch(query)
    }

    private func fetch(_ query: RadioDirectory.Query) async {
        isLoading = true
        hasFailed = false
        do {
            let found = try await directory.stations(query, page: page)
            guard asked == query else { return }
            stations = RadioStation.merged(stations + found.stations)
            hasMore = found.hasMore
            page += 1
        } catch {
            // Remplacée par une autre recherche, ou écran quitté : rien à dire.
            guard asked == query else { return }
            if Task.isCancelled { asked = nil } else { hasFailed = true }
        }
        isLoading = false
    }
}

/// Ce que l'annuaire a répondu, avec la suite qui se charge en descendant.
private struct RadioResults: View {
    let list: RadioList
    let more: () async -> Void

    var body: some View {
        if !list.stations.isEmpty { RadioCard(stations: list.stations) }
        if list.isLoading {
            ProgressView().frame(maxWidth: .infinity).padding()
        } else if list.hasFailed {
            ContentUnavailableView {
                Label { Text(LocalizedStringResource("radio.list.failed", defaultValue: "Couldn’t load the stations.", comment: "Message when the directory of live radio stations did not answer. A Try Again button follows.")) } icon: { Image(systemName: "wifi.exclamationmark") }
            } actions: {
                Button("Try Again") { Task { await more() } }
            }
        } else if list.stations.isEmpty {
            ContentUnavailableView("No Results", systemImage: "magnifyingglass")
        } else if list.hasMore {
            Color.clear.frame(height: 1).onAppear { Task { await more() } }
        }
    }
}

/// Les radios trouvées par la recherche générale, au-dessus des podcasts et des livres.
struct RadioSearchSection: View {
    let query: String
    @State private var stations: [RadioStation] = []

    var body: some View {
        // Une vraie pile, même vide : sans vue à l'écran, la recherche ci-dessous ne partirait jamais.
        VStack(alignment: .leading, spacing: 8) {
            if !stations.isEmpty {
                Text(AudioSource.radios.title).font(.headline).accessibilityAddTraits(.isHeader).padding(.horizontal)
                RadioCard(stations: stations)
            }
        }
        .task(id: query) {
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            let found = try? await RadioDirectory().stations(.init(name: query)).stations
            guard !Task.isCancelled else { return }
            // Celles du pays d'abord : « Nostalgie » existe aussi en Belgique et en Côte d'Ivoire.
            let home = RadioView.homeCountry
            stations = Array(((found ?? []).filter { $0.country == home } + (found ?? []).filter { $0.country != home }).prefix(5))
        }
    }
}

struct RadioCard: View {
    let stations: [RadioStation]

    var body: some View {
        LazyVStack(spacing: 0) {
            ForEach(stations) { station in
                RadioRow(station: station)
                if station.id != stations.last?.id { Divider().padding(.leading, 76) }
            }
        }
        .yourPodsGlass(role: .card, cornerRadius: 12)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal)
    }
}

private struct RadioRow: View {
    let station: RadioStation
    private var player: RadioPlayer { .shared }

    var body: some View {
        let isCurrent = player.station?.id == station.id
        HStack(spacing: 12) {
            Button { player.toggle(station) } label: {
                HStack(spacing: 12) {
                    RadioLogo(urls: station.logos, size: 48)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: station.name).font(.subheadline.bold()).foregroundStyle(isCurrent ? Color.accentColor : .primary).lineLimit(2)
                        if isCurrent {
                            RadioStatus(player: player).font(.caption).foregroundStyle(.secondary)
                        } else if !station.genres.isEmpty {
                            Text(verbatim: station.genres).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                    if isCurrent {
                        Image(systemName: player.isMeantToPlay ? "pause.circle.fill" : "play.circle.fill").font(.title2).foregroundStyle(Color.accentColor).accessibilityHidden(true)
                    }
                }
                .multilineTextAlignment(.leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            RadioFavoriteButton(station: station)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }
}

private struct RadioFavoriteButton: View {
    let station: RadioStation

    private static func title(isKept: Bool) -> String {
        isKept ? String(localized: "radio.favorite.remove", defaultValue: "Remove from Favorites", comment: "Button that no longer keeps a live radio station.")
            : String(localized: "radio.favorite.add", defaultValue: "Add to Favorites", comment: "Button that keeps a live radio station.")
    }

    var body: some View {
        let isKept = RadioFavorites.shared.contains(station)
        Button { RadioFavorites.shared.toggle(station) } label: {
            Image(systemName: isKept ? "star.fill" : "star")
                .foregroundStyle(isKept ? Color.yellow : Color.secondary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Self.title(isKept: isKept))
        .macTooltip(Self.title(isKept: isKept))
    }
}

/// Le logo de la radio, entier sur fond blanc : beaucoup sont faits pour cela.
private struct RadioLogo: View {
    let urls: [URL]
    let size: CGFloat

    var body: some View {
        picture(from: urls)
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: size * 0.18))
            .accessibilityHidden(true)
    }

    /// Une image qui ne vient pas laisse la place à la suivante, puis au dessin d'une radio.
    private func picture(from urls: [URL]) -> AnyView {
        guard let url = urls.first else {
            return AnyView(Image(systemName: "radio").font(.system(size: size * 0.42)).foregroundStyle(.secondary).frame(width: size, height: size).background(.quaternary))
        }
        return AnyView(CachedAsyncImage(url: url) { image in
            image.resizable().aspectRatio(contentMode: .fit).padding(size * 0.06).frame(width: size, height: size).background(Color.white)
        } placeholder: {
            picture(from: Array(urls.dropFirst()))
        })
    }
}

/// Où en est la radio : le titre annoncé, « En direct », ou ce qui l'empêche.
private struct RadioStatus: View {
    let player: RadioPlayer
    /// Faux là où la barre de temps le montre déjà.
    var showsDelay = true

    var body: some View {
        switch player.state {
        case .connecting: Text(LocalizedStringResource("radio.connecting", defaultValue: "Connecting…", comment: "Shown while a live radio station starts."))
        case .failed: Text(LocalizedStringResource("radio.failed", defaultValue: "This station isn’t answering.", comment: "Shown when a live radio station could not be played."))
        case .idle, .paused: Text(LocalizedStringResource("radio.paused", defaultValue: "Paused", comment: "Shown when a live radio station is paused."))
        case .playing:
            if let shift = player.shift, !shift.isLive, showsDelay || player.title == nil { RadioDelay(behind: shift.behind) }
            else if let title = player.title { Text(verbatim: title).lineLimit(1) }
            else { Text(LocalizedStringResource("radio.live", defaultValue: "Live", comment: "Shown while a live radio station plays.")) }
        }
    }
}

/// « En direct » n'est plus vrai : de combien on est en retard.
private struct RadioDelay: View {
    let behind: Int

    static func text(_ seconds: Int) -> String {
        "−" + Duration.seconds(seconds).formatted(.time(pattern: seconds < 3600 ? .minuteSecond : .hourMinuteSecond))
    }

    var body: some View {
        Text(LocalizedStringResource("radio.behind", defaultValue: "\(Self.text(behind)) behind live", comment: "How far a radio station is played behind the live broadcast. The placeholder is a time such as −5:30."))
            .monospacedDigit()
    }
}

/// Reculer, avancer, et revenir au direct.
private struct RadioTimeline: View {
    let player: RadioPlayer
    @State private var dragged: Double?

    private static func title(behind: Double) -> String {
        Int(behind) < RadioShift.live ? String(localized: "radio.live", defaultValue: "Live", comment: "Shown while a live radio station plays.") : RadioDelay.text(Int(behind))
    }

    var body: some View {
        if let shift = player.shift, shift.reach > 0 {
            let reach = Double(shift.reach)
            let behind = dragged ?? Double(shift.behind)
            VStack(spacing: 0) {
                Slider(value: Binding { reach - min(behind, reach) } set: { dragged = reach - $0 }, in: 0...reach)
                // La fin du geste n'est pas toujours annoncée, et VoiceOver n'en a pas : on part dès que le curseur s'arrête.
                .task(id: dragged) {
                    guard let target = dragged, (try? await Task.sleep(for: .milliseconds(300))) != nil else { return }
                    player.seek(behind: target)
                    dragged = nil
                }
                .accessibilityLabel(String(localized: "radio.timeline", defaultValue: "Position in the Broadcast", comment: "Slider that moves back and forward in a live radio broadcast."))
                .accessibilityValue(Self.title(behind: behind))
                HStack {
                    Text(verbatim: RadioDelay.text(Int(Int(behind) < RadioShift.live ? reach : behind))).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Spacer()
                    Button { player.goLive() } label: {
                        HStack(spacing: 5) {
                            Circle().fill(shift.isLive ? Color.red : .secondary).frame(width: 7, height: 7)
                            if shift.isLive { Text(LocalizedStringResource("radio.live", defaultValue: "Live", comment: "Shown while a live radio station plays.")) }
                            else { Text(LocalizedStringResource("radio.golive", defaultValue: "Back to Live", comment: "Button that returns to the live broadcast of a radio station.")) }
                        }
                        .font(.caption.bold())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(shift.isLive)
                }
            }
            .frame(maxWidth: 460)
        }
    }
}

private struct RadioSkipButton: View {
    let player: RadioPlayer
    let isForward: Bool
    let size: CGFloat

    private static func title(isForward: Bool) -> String {
        isForward ? String(localized: "radio.forward", defaultValue: "Forward 30 Seconds", comment: "Button that moves forward in a radio broadcast.")
            : String(localized: "radio.back", defaultValue: "Back 15 Seconds", comment: "Button that moves back in a radio broadcast.")
    }

    var body: some View {
        let isOff = player.shift == nil || isForward && player.shift?.isLive == true
        Button { player.skip(isForward ? 30 : -15) } label: {
            Image(systemName: isForward ? "goforward.30" : "gobackward.15")
                .font(.system(size: size))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isOff)
        .opacity(isOff ? 0.35 : 1)
        .accessibilityLabel(Self.title(isForward: isForward))
        .macTooltip(Self.title(isForward: isForward))
    }
}

private struct RadioPlayButton: View {
    let player: RadioPlayer
    let size: CGFloat

    var body: some View {
        Button { player.isMeantToPlay ? player.pause() : player.resume() } label: {
            Image(systemName: player.isMeantToPlay ? "pause.fill" : "play.fill")
                .font(.system(size: size))
                .frame(width: max(44, size * 2), height: max(44, size * 2))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(player.isMeantToPlay ? "Pause" : "Play")
        .macTooltip(player.isMeantToPlay ? "Pause" : "Play")
    }
}

/// La radio en cours, à la place du mini-lecteur.
struct RadioBar: View {
    @Environment(SleepTimerManager.self) private var sleepTimer
    @Environment(SettingsManager.self) private var settings
    @State private var showsPlayer = false
    private var player: RadioPlayer { .shared }

    var body: some View {
        if let station = player.station {
            HStack(spacing: 8) {
                Button { showsPlayer = true } label: {
                    HStack(spacing: 12) {
                        RadioLogo(urls: station.logos, size: 48)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: station.name).font(.subheadline.bold()).lineLimit(1)
                            RadioStatus(player: player).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                if sleepTimer.isActive {
                    Text(verbatim: sleepTimer.formattedRemaining).font(.caption.monospacedDigit()).foregroundStyle(.indigo)
                }
                if player.shift != nil { RadioSkipButton(player: player, isForward: false, size: 20) }
                RadioPlayButton(player: player, size: 22)
                Button { player.close() } label: {
                    Image(systemName: "xmark").font(.footnote.bold()).foregroundStyle(.secondary).frame(width: 40, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "radio.close", defaultValue: "Close the Radio", comment: "Button that stops a live radio station and gives the player back to the episode."))
                .macTooltip(String(localized: "radio.close", defaultValue: "Close the Radio", comment: "Button that stops a live radio station and gives the player back to the episode."))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: 640)
            .yourPodsGlass(role: .floatingChrome, cornerRadius: 20)
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .padding(.horizontal, 10)
            .padding(.bottom, 10)
            .sheet(isPresented: $showsPlayer) {
                RadioPlayerSheet()
                    .environment(sleepTimer)
                    .environment(settings)
            }
        }
    }
}

/// La radio en grand : ce qui passe, les favoris, la minuterie et la sortie audio.
private struct RadioPlayerSheet: View {
    @Environment(SleepTimerManager.self) private var sleepTimer
    @Environment(SettingsManager.self) private var settings
    @Environment(\.dismiss) private var dismiss
    @State private var showsTimer = false
    private var player: RadioPlayer { .shared }

    var body: some View {
        NavigationStack {
            VStack(spacing: 10) {
                if let station = player.station {
                    RadioLogo(urls: station.logos, size: 96)
                    VStack(spacing: 6) {
                        Text(verbatim: station.name).font(.title2.bold())
                        RadioStatus(player: player, showsDelay: false).font(.body).foregroundStyle(.secondary)
                    }
                    .multilineTextAlignment(.center)
                    RadioTimeline(player: player)
                    HStack(spacing: 24) {
                        RadioSkipButton(player: player, isForward: false, size: 28)
                        RadioPlayButton(player: player, size: 36)
                        RadioSkipButton(player: player, isForward: true, size: 28)
                    }
                    HStack(spacing: 28) {
                        Button { showsTimer = true } label: {
                            HStack(spacing: 6) {
                                Image(systemName: sleepTimer.isActive ? "moon.zzz.fill" : "moon.zzz")
                                if sleepTimer.isActive { Text(verbatim: sleepTimer.formattedRemaining).font(.subheadline.monospacedDigit()) }
                            }
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(String(localized: "Sleep Timer"))
                        .macTooltip(String(localized: "Sleep Timer"))
                        RadioFavoriteButton(station: station)
                        #if os(iOS)
                        RoutePickerView().frame(width: 44, height: 44)
                        #endif
                    }
                    .font(.title3)
                }
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    AdaptiveToolbarButton("Done", systemImage: "xmark", semantic: .close) { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .sheet(isPresented: $showsTimer) {
            // Une radio n'a pas de fin d'épisode à attendre.
            SleepTimerSheet(offersEndOfEpisode: false)
                .environment(sleepTimer)
                .environment(settings)
                .presentationDetents([.medium, .large])
        }
        .onChange(of: player.isActive) { _, isActive in if !isActive { dismiss() } }
    }
}

/// Les radios favorites sur l'accueil : une pression, et ça joue.
struct FavoriteRadiosShelf: View {
    private var player: RadioPlayer { .shared }

    var body: some View {
        let stations = RadioFavorites.shared.stations
        if !stations.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Text(LocalizedStringResource("radio.home.title", defaultValue: "Your Radio Stations", comment: "Heading on the Home screen above the live radio stations the listener kept."))
                    .font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(stations) { station in
                            let isPlaying = player.station?.id == station.id && player.isMeantToPlay
                            Button { player.toggle(station) } label: {
                                VStack(spacing: 6) {
                                    RadioLogo(urls: station.logos, size: 84)
                                        .overlay { if isPlaying { RoundedRectangle(cornerRadius: 15).strokeBorder(Color.accentColor, lineWidth: 3) } }
                                    Text(verbatim: station.name).font(.caption).lineLimit(2).multilineTextAlignment(.center)
                                }
                                .frame(width: 92)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityElement(children: .combine)
                            .accessibilityAddTraits(isPlaying ? .isSelected : [])
                        }
                    }
                    .padding(.horizontal)
                }
            }
        }
    }
}
