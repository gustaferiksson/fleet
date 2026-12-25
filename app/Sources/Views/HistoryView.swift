import SwiftUI

struct HistoryView: View {
    @Environment(HostStore.self) private var store
    @State private var history: FleetHistory?
    @State private var error: String?

    init(history: FleetHistory? = nil) {
        _history = State(initialValue: history)
    }

    var body: some View {
        let days = Dictionary(grouping: history?.events ?? []) { Calendar.current.startOfDay(for: $0.time) }
            .sorted { $0.key > $1.key }

        Form {
            if let history, !history.unreached.isEmpty {
                Section {
                    Label("No answer from \(history.unreached.formatted()), so some events may be missing.", systemImage: "network.slash")
                        .foregroundStyle(.secondary)
                }
            }

            ForEach(days, id: \.key) { day, events in
                Section(title(for: day)) {
                    ForEach(events, id: \.self) { event in
                        if let host = store.hosts.first(where: { $0.name == event.host }) {
                            NavigationLink(value: event.service.map { Route.logs(host, service: $0) } ?? .host(host)) {
                                HistoryRow(event: event)
                            }
                        } else {
                            HistoryRow(event: event)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .overlay {
            if let error, history == nil {
                ContentUnavailableView {
                    Label("History Unavailable", systemImage: "network.slash")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") { Task { await load() } }
                }
            } else if history == nil {
                ProgressView()
            } else if days.isEmpty {
                ContentUnavailableView("No Events Yet", systemImage: "clock.arrow.circlepath", description: Text("Every notification your watchers send is listed here."))
            }
        }
        .navigationTitle("History")
        .toolbarTitleDisplayMode(.inline)
        .task { await load() }
        .refreshable { await load() }
    }

    private func title(for day: Date) -> String {
        if Calendar.current.isDateInToday(day) { return "Today" }
        if Calendar.current.isDateInYesterday(day) { return "Yesterday" }
        return day.formatted(.dateTime.weekday(.wide).day().month(.wide))
    }

    private func load() async {
        do {
            history = try await store.history()
            error = nil
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }
}

struct HistoryRow: View {
    let event: HistoryEvent

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: health.symbol)
                .foregroundStyle(health.color)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 4) {
                Text(message)
                HStack(spacing: 12) {
                    Text(event.host)
                    if event.resolved {
                        Label("After \(outage)", systemImage: "timer")
                            .labelStyle(.titleAndIcon)
                            .labelIconToTitleSpacing(4)
                    }
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }

            Spacer(minLength: 0)

            Text(event.time, format: .dateTime.hour().minute())
                .font(.footnote)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private var message: String {
        guard let service = event.service else { return event.message }
        return event.message.replacingOccurrences(of: service, with: Service.displayName(of: service))
    }

    private var outage: String {
        Duration.seconds(max(event.time.timeIntervalSince(event.since), 1))
            .formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2))
    }

    private var health: HostHealth {
        if event.resolved { return .ok }
        return switch event.kind {
        case "unreachable", "watcher-unreachable": .unreachable
        case "rebooted": .rebooting
        default: .failing(1)
        }
    }
}
