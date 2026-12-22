import SwiftUI
import WidgetKit

struct PassagesEntry: TimelineEntry {
    let date: Date
    let passages: [KeptPassage]
}

struct PassagesProvider: TimelineProvider {
    func placeholder(in context: Context) -> PassagesEntry { PassagesEntry(date: .now, passages: []) }

    func getSnapshot(in context: Context, completion: @escaping (PassagesEntry) -> Void) {
        completion(PassagesEntry(date: .now, passages: KeptPassages.read()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<PassagesEntry>) -> Void) {
        let passages = KeptPassages.read()
        let first = (Date.now.timeIntervalSince1970 / KeptPassages.turn).rounded(.down) * KeptPassages.turn
        let turns = (1...8).map { Date(timeIntervalSince1970: first + Double($0) * KeptPassages.turn) }
        completion(Timeline(entries: ([Date.now] + turns).map { PassagesEntry(date: $0, passages: passages) }, policy: .atEnd))
    }
}

/// Les passages gardés, sur l'écran d'accueil ou verrouillé. Toucher un passage le lit.
struct PassagesWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: KeptPassages.widgetKind, provider: PassagesProvider()) { entry in
            PassagesWidgetView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Saved Passages")
        .description("The passages you kept from your podcasts and books.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .accessoryRectangular])
    }
}

private struct PassagesWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: PassagesEntry

    private var count: Int {
        switch family {
        case .systemLarge: 5
        case .systemMedium: 3
        default: 1
        }
    }

    var body: some View {
        let shown = KeptPassages.shown(entry.passages, count: count, at: entry.date)
        if let only = shown.first, count == 1 {
            PassageView(passage: only, lines: family == .accessoryRectangular ? 2 : 5)
                .widgetURL(only.url)
        } else if shown.isEmpty {
            VStack(spacing: 6) {
                if family != .accessoryRectangular { Image(systemName: "text.quote").font(.title2).foregroundStyle(.secondary) }
                Text("No passages yet").font(.caption).foregroundStyle(.secondary)
            }
        } else {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(shown) { passage in
                    if let url = passage.url {
                        Link(destination: url) { PassageView(passage: passage, lines: family == .systemMedium ? 1 : 2) }
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }
}

private struct PassageView: View {
    let passage: KeptPassage
    let lines: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: passage.text).font(.caption.weight(.medium)).lineLimit(lines)
            Text(verbatim: "\(passage.moment) · \(passage.episode)").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
