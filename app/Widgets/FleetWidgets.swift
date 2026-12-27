import SwiftUI
import WidgetKit

@main
struct FleetWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "fleet", provider: FleetProvider()) { entry in
            FleetWidgetContainer(entry: entry)
        }
        .configurationDisplayName("Fleet")
        .description("The state of your hosts and what is failing.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}

private struct FleetWidgetContainer: View {
    @Environment(\.widgetFamily) private var family
    let entry: FleetEntry

    var body: some View {
        FleetWidgetView(entry: entry, family: family)
            .containerBackground(Color.card, for: .widget)
    }
}

private struct FleetProvider: TimelineProvider {
    func placeholder(in context: Context) -> FleetEntry {
        FleetEntry(date: .now, hosts: [], checkedAt: nil)
    }

    func getSnapshot(in context: Context, completion: @escaping @Sendable (FleetEntry) -> Void) {
        Task {
            let store = HostStore(defaults: HostStore.widgetDefaults)
            completion(await current(of: context.isPreview && store.hosts.isEmpty ? DemoFleet.makeStore() : store))
        }
    }

    func getTimeline(in context: Context, completion: @escaping @Sendable (Timeline<FleetEntry>) -> Void) {
        Task {
            let entry = await current(of: HostStore(defaults: HostStore.widgetDefaults))
            completion(Timeline(entries: [entry], policy: .after(.now + 1_200)))
        }
    }

    private func current(of store: HostStore) async -> FleetEntry {
        let last = store.widgetEntry
        await store.refresh()
        return store.isConnected ? store.widgetEntry : last
    }
}
