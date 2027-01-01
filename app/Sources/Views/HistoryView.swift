import SwiftUI

struct HistoryView: View {
    @Environment(HostStore.self) private var store
    @State private var history: FleetHistory?
    @State private var error: String?

    init(history: FleetHistory? = nil) {
        _history = State(initialValue: history)
    }

    var body: some View {
        let days = Dictionary(grouping: history?.items ?? []) { Calendar.current.startOfDay(for: $0.start) }
            .sorted { $0.key > $1.key }

        Form {
            if let history, !history.unreached.isEmpty {
                Section {
                    Label("No answer from \(history.unreached.formatted()), so some events may be missing.", systemImage: "network.slash")
                        .foregroundStyle(.secondary)
                }
            }

            ForEach(days, id: \.key) { day, items in
                Section {
                    ForEach(items, id: \.self) { item in
                        NavigationLink(value: Route.event(item)) {
                            HistoryRow(item: item, hostName: store.hosts.first { $0.name == item.host }?.displayName ?? item.host)
                        }
                    }
                } header: {
                    Text(title(for: day))
                        .foregroundStyle(Color.quiet)
                }
            }
        }
        .formStyle(.grouped)
        .backdrop()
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
                ContentUnavailableView("No Events Yet", systemImage: "clock.arrow.circlepath", description: Text("Alerts, approvals and what you did from Fleet are listed here."))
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
    let item: HistoryItem
    let hostName: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: item.symbol)
                .foregroundStyle(item.color)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 4) {
                Text(item.title)
                    .truncationMode(.middle)
                Text([hostName, item.outcome].compactMap(\.self).joined(separator: " \u{00B7} "))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)

            Spacer(minLength: 0)

            Text(item.start, format: .dateTime.hour().minute())
                .font(.footnote)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

struct HistoryItemView: View {
    @Environment(HostStore.self) private var store
    let item: HistoryItem
    @State private var lines: [LogLine] = []

    var body: some View {
        let host = store.hosts.first { $0.name == item.host }

        Form {
            Section {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Image(systemName: item.symbol)
                        .foregroundStyle(item.color)
                    VStack(alignment: .leading, spacing: 8) {
                        Text(item.title)
                            .font(.headline)
                        ForEach(Array((item.dialog?.text ?? []).dropFirst().enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .textSelection(.enabled)
                }
            }

            Section {
                if item.kind == "approval" {
                    LabeledContent("Answer", value: item.answer ?? "Closed on the Mac")
                }
                if let by = item.by {
                    LabeledContent("From", value: by)
                }
                if let app = item.dialog?.app, !app.isEmpty {
                    LabeledContent("App", value: app)
                }
                LabeledContent(item.end == nil ? "Time" : "Started", value: item.start.formatted(date: .abbreviated, time: .standard))
                if let end = item.end {
                    LabeledContent("Ended", value: end.formatted(date: .abbreviated, time: .standard))
                    LabeledContent("Lasted", value: item.duration(until: end))
                }
            }

            Section {
                if let host {
                    NavigationLink(value: Route.host(host)) { LabeledContent("Host", value: host.displayName) }
                    if let service = item.service {
                        NavigationLink(value: Route.logs(host, service: service)) { LabeledContent("Logs", value: Service.displayName(of: service)) }
                    }
                } else {
                    LabeledContent("Host", value: item.host)
                }
            }

            if !lines.isEmpty {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(lines) { line in
                            Text("\(Text(line.time, format: .dateTime.hour().minute().second()).foregroundStyle(.secondary)) \(line.message)")
                                .foregroundStyle(line.priority <= 3 ? .red : line.priority == 4 ? .orange : .primary)
                        }
                    }
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                } header: {
                    Text("Before It Failed")
                        .foregroundStyle(Color.quiet)
                }
            }
        }
        .formStyle(.grouped)
        .backdrop()
        .navigationTitle("Details")
        .toolbarTitleDisplayMode(.inline)
        .task { await loadLines(from: host) }
    }

    private func loadLines(from host: Host?) async {
        guard let host, let service = item.service, ["service-failed", "crash-loop"].contains(item.kind),
              let log = try? await AgentClient(address: host.address, spkiId: host.spkiId).logs(service: service, lines: 2000, follow: false, signedBy: store.readKey())
        else { return }

        // A watcher that has to ask notices a failure up to a minute late.
        let window = item.start - 180 ... item.start + 5
        var found: [LogLine] = []
        do {
            for try await line in log where window.contains(line.time) { found.append(line) }
        } catch {
            return
        }
        lines = found.suffix(12)
    }
}

extension HistoryItem {
    var title: String {
        if kind == "needs-approval", end != nil { return "Waited for your approval" }
        guard let service else { return message }
        return message.replacingOccurrences(of: service, with: Service.displayName(of: service))
    }

    var outcome: String? {
        if kind == "approval" { return answer.map { [$0, by].compactMap(\.self).joined(separator: " \u{00B7} ") } ?? "Closed on the Mac" }
        return kind == "report" ? nil : by ?? end.map(duration)
    }

    var symbol: String {
        switch kind {
        case "approval": answer.map { Approvals.refuses($0) ? "xmark.circle" : "checkmark.circle" } ?? "questionmark.circle"
        case "report": "info.circle"
        case "restart", "reboot": "arrow.clockwise"
        case "quit": "xmark.app"
        case "login": "lock.open"
        case "amped": "sun.max"
        case "update": "arrow.down.circle"
        default: end == nil ? health.symbol : "checkmark.circle"
        }
    }

    var color: Color {
        let isAlert = !["approval", "report", "restart", "reboot", "quit", "login", "amped", "update"].contains(kind)
        return isAlert && end == nil ? health.color : .secondary
    }

    func duration(until end: Date) -> String {
        Duration.seconds(max(end.timeIntervalSince(start), 1))
            .formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2))
    }

    private var health: HostHealth {
        switch kind {
        case "unreachable", "watcher-unreachable": .unreachable
        case "needs-approval": .needsApproval
        case "needs-unlock": .locked
        case "rebooted": .rebooting
        default: .failing(1)
        }
    }
}
