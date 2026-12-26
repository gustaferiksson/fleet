import SwiftUI

enum Route: Hashable {
    case host(Host)
    case logs(Host, service: String)
    case history
}

struct HostsView: View {
    @Environment(HostStore.self) private var store
    @State private var path: [Route] = []
    @State private var isEnrolling = false
    @State private var isShowingSettings = false
    @State private var error: String?
    #if os(iOS)
    @Environment(\.scenePhase) private var scenePhase
    @State private var update: AppUpdate?
    #endif

    var body: some View {
        NavigationStack(path: $path) {
            Form {
                if !store.hosts.isEmpty {
                    Section {
                        FleetSummary(
                            hosts: store.hosts.map { ($0.name, store.health(of: $0)) },
                            serviceCount: store.hosts.compactMap { store.readings[$0.name]?.status?.services.count }.reduce(0, +),
                            checkedAt: store.refreshedAt
                        )
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 4, trailing: 0))
                    } header: {
                        #if os(macOS)
                        Text("Hosts")
                            .font(.largeTitle.bold())
                            .foregroundStyle(.primary)
                            .padding(.bottom, 8)
                        #endif
                    }
                }

                #if os(iOS)
                if let update {
                    Section {
                        Link(destination: AppUpdate.installURL) {
                            Label("Install Fleet \(update.version)", systemImage: "arrow.down.circle")
                        }
                    }
                }
                #endif

                if let delayedWatcher {
                    Section {
                        Button { isShowingSettings = true } label: {
                            WatcherDelayRow(lastSeen: delayedWatcher.lastSeen)
                        }
                        .foregroundStyle(.primary)
                    }
                }

                if store.needsHostPush {
                    Section {
                        Button("Send Host List") { Task { await pushHosts() } }
                    } footer: {
                        Text("Your watchers have an older host list than this device.")
                    }
                }

                ForEach(store.hosts) { host in
                    Section {
                        NavigationLink(value: Route.host(host)) {
                            HostCard(
                                host: host,
                                health: store.health(of: host),
                                status: store.readings[host.name]?.status,
                                alerts: store.overviews[host.id]?.alerts ?? [],
                                lastSeen: store.overviews[host.id]?.lastSeen ?? store.readings[host.name]?.reachedAt
                            )
                        }
                        .swipeActions {
                            Button("Remove", role: .destructive) { Task { await remove(host) } }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            #if os(iOS)
            .listSectionSpacing(12)
            #endif
            .overlay {
                if store.hosts.isEmpty {
                    ContentUnavailableView {
                        Label("No Hosts", systemImage: "server.rack")
                    } description: {
                        Text("Run fleet install on a server, then scan the code it prints.")
                    } actions: {
                        Button("Enroll Host") { isEnrolling = true }
                            .buttonStyle(.glassProminent)
                    }
                }
            }
            .navigationTitle("Hosts")
            #if os(macOS)
            .toolbar(removing: .title)
            #endif
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .host(let host): HostDetailView(host: host)
                case .logs(let host, let service): LogsView(host: host, service: service)
                case .history: HistoryView()
                }
            }
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    Button("Settings", systemImage: "gearshape") { isShowingSettings = true }
                }
                #if os(macOS)
                ToolbarSpacer(.flexible)
                #endif
                ToolbarItem(placement: .primaryAction) {
                    Button("History", systemImage: "clock.arrow.circlepath") { path.append(.history) }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("Enroll Host", systemImage: "plus") { isEnrolling = true }
                }
            }
            .sheet(isPresented: $isEnrolling) { EnrollView() }
            .sheet(isPresented: $isShowingSettings) { SettingsView() }
            .alert("Could Not Update Watchers", isPresented: .init(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK") {}
            } message: {
                Text(error ?? "")
            }
            .task {
                while !Task.isCancelled {
                    await store.refresh()
                    try? await Task.sleep(for: .seconds(30))
                }
            }
            #if os(iOS)
            .task(id: scenePhase) {
                guard scenePhase == .active, let available = await AppUpdate.available() else { return }
                update = available
            }
            #endif
            .refreshable { await store.refresh() }
            .onChange(of: store.openedLink, initial: true) { openLink() }
            .onChange(of: store.hosts) { openLink() }
        }
    }

    private var delayedWatcher: WatcherSighting? {
        guard let primary = store.watchers.first(where: \.isPrimary), let sighting = store.sightings[primary.id] else { return nil }
        guard let lastSeen = sighting.lastSeen, lastSeen > .now - 180 else { return sighting }
        return nil
    }

    private func openLink() {
        guard let link = store.openedLink, let host = store.hosts.first(where: { $0.name == link.host }) else { return }

        store.openedLink = nil
        path = [.host(host)] + (link.service.map { [.logs(host, service: $0)] } ?? [])
    }

    private func remove(_ host: Host) async {
        guard let index = store.hosts.firstIndex(of: host) else { return }

        do {
            try await store.remove(atOffsets: IndexSet(integer: index))
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func pushHosts() async {
        do {
            try await store.pushHosts()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct FleetSummary: View {
    let hosts: [(name: String, health: HostHealth)]
    let serviceCount: Int
    let checkedAt: Date?

    var body: some View {
        let headline = headline
        HStack(spacing: 12) {
            Image(systemName: headline.health == .unreachable ? "xmark.circle.fill" : headline.health.symbol)
                .font(.title)
                .foregroundStyle(headline.health.color)

            VStack(alignment: .leading, spacing: 4) {
                Text(headline.title)
                    .font(.title2.bold())
                    .lineLimit(1)

                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(counts)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 0)
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        if let checked = checked(at: context.date) {
                            Text(checked)
                                .lineLimit(1)
                        }
                    }
                    .layoutPriority(1)
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(.trailing, 4)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    private var headline: (health: HostHealth, title: String) {
        let unreachable = hosts.filter { $0.health == .unreachable }
        if let first = unreachable.first {
            return (.unreachable, unreachable.count == 1 ? "\(first.name) unreachable" : "\(unreachable.count) hosts unreachable")
        }

        let failing = hosts.compactMap { host -> (name: String, count: Int)? in
            guard case .failing(let count) = host.health else { return nil }
            return (host.name, count)
        }
        if let first = failing.first {
            let total = failing.map(\.count).reduce(0, +)
            return (.failing(total), failing.count == 1 ? "\(total) failing on \(first.name)" : "\(total) failing on \(failing.count) hosts")
        }

        let rebooting = hosts.filter { $0.health == .rebooting }
        if let first = rebooting.first {
            return (.rebooting, rebooting.count == 1 ? "\(first.name) rebooting" : "\(rebooting.count) hosts rebooting")
        }

        if hosts.contains(where: { $0.health == .unknown }) { return (.unknown, "Checking") }
        return (.ok, "All OK")
    }

    private var counts: String {
        let hostCount = "\(hosts.count) \(hosts.count == 1 ? "host" : "hosts")"
        return serviceCount > 0 ? "\(hostCount), \(serviceCount) services" : hostCount
    }

    private func checked(at date: Date) -> String? {
        guard let checkedAt else { return nil }

        let elapsed = date.timeIntervalSince(checkedAt)
        return elapsed < 5 ? "Checked just now" : "Checked \(Duration.seconds(elapsed).formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 1))) ago"
    }
}

struct WatcherDelayRow: View {
    let lastSeen: Date?

    var body: some View {
        Label {
            Text("Notifications may be delayed")
            if let lastSeen {
                Text("Watcher last seen \(Text(lastSeen, format: .relative(presentation: .numeric, unitsStyle: .narrow)))")
            } else {
                Text("Watcher not reachable")
            }
        } icon: {
            Image(systemName: "bell.badge.slash")
                .foregroundStyle(.orange)
        }
    }
}

struct HostCard: View {
    let host: Host
    let health: HostHealth
    let status: HostStatus?
    let alerts: [HostAlert]
    let lastSeen: Date?

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: health.symbol)
                .font(.title2)
                .foregroundStyle(health.color)
                .frame(width: 32)

            VStack(alignment: .leading, spacing: 4) {
                ViewThatFits(in: .horizontal) {
                    titleRow(state: stateTitle)
                    titleRow(state: health.title)
                }

                detailRow
            }
        }
        .padding(.vertical, 4)
    }

    private var stateTitle: String {
        guard case .failing = health, problems.count == 1, let problem = problems.first else { return health.title }
        return "\(problem) failing"
    }

    private func titleRow(state: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(host.name)
                .font(.headline)
                .lineLimit(1)
            Spacer(minLength: 0)
            if health != .ok {
                Text(state)
                    .font(.subheadline)
                    .foregroundStyle(health.color)
                    .lineLimit(1)
                    .layoutPriority(1)
            }
        }
    }

    @ViewBuilder
    private var detailRow: some View {
        let items = detailItems
        if health == .unreachable || status == nil {
            Group {
                if let lastSeen {
                    Text("Last seen \(Text(lastSeen, format: .relative(presentation: .numeric, unitsStyle: .narrow)))")
                } else {
                    Text(host.address)
                }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        } else {
            ViewThatFits(in: .horizontal) {
                ForEach(0..<items.count, id: \.self) { dropped in
                    HStack(spacing: 12) {
                        ForEach(items.dropFirst(dropped)) { item in
                            HStack(spacing: 4) {
                                Image(systemName: item.symbol)
                                    .foregroundStyle(.secondary)
                                item.value
                                    .foregroundStyle(item.tint)
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(item.label)
                        }
                    }
                    .fixedSize()
                }
            }
            .font(.footnote)
            .monospacedDigit()
            .lineLimit(1)
        }
    }

    private struct DetailItem: Identifiable {
        let symbol: String
        let value: Text
        let tint: Color
        let label: String

        var id: String { symbol }
    }

    private var detailItems: [DetailItem] {
        guard let status else { return [] }

        let disk = Double(status.disk.usedBytes) / Double(max(status.disk.totalBytes, 1))
        let memory = Double(status.memory.usedBytes) / Double(max(status.memory.totalBytes, 1))
        let percent = FloatingPointFormatStyle<Double>.Percent.percent.precision(.fractionLength(0))
        let uptime = Duration.seconds(Date.now.timeIntervalSince(status.bootTime)).formatted(.units(allowed: [.days, .hours, .minutes], width: .narrow, maximumUnitCount: 1))
        let staleSince = lastSeen.flatMap { $0 < .now - 120 ? $0 : nil }
        let seen = staleSince.map {
            DetailItem(symbol: "antenna.radiowaves.left.and.right", value: Text($0, format: .relative(presentation: .numeric, unitsStyle: .narrow)), tint: .secondary, label: "Last seen \($0.formatted(.relative(presentation: .numeric)))")
        }
        return [seen].compactMap(\.self) + [
            DetailItem(symbol: "clock", value: Text(uptime), tint: .secondary, label: "Up \(uptime)"),
            DetailItem(symbol: "square.stack.3d.up", value: Text("\(status.services.count)"), tint: .secondary, label: "\(status.services.count) services"),
            DetailItem(symbol: "internaldrive", value: Text(disk, format: percent), tint: UsageBar.tint(for: disk), label: "Disk \(disk.formatted(percent))"),
            DetailItem(symbol: "memorychip", value: Text(memory, format: percent), tint: UsageBar.tint(for: memory), label: "Memory \(memory.formatted(percent))"),
        ]
    }

    private var problems: [String] {
        let fromAlerts = alerts.filter { $0.kind != "unreachable" }.map { $0.service.map { Service.displayName(of: $0) } ?? $0.summary }
        return fromAlerts.isEmpty ? (status?.services.filter { $0.state == .failed }.map(\.name) ?? []) : fromAlerts
    }
}

struct UsageBar: View {
    let fraction: Double

    var body: some View {
        Capsule()
            .fill(.quaternary)
            .frame(height: 4)
            .overlay(alignment: .leading) {
                GeometryReader { proxy in
                    Capsule()
                        .fill(Self.tint(for: fraction))
                        .frame(width: max(proxy.size.width * min(max(fraction, 0), 1), 4))
                }
            }
            .accessibilityHidden(true)
    }

    static func tint(for fraction: Double) -> Color {
        if fraction > 0.9 { return .red }
        if fraction > 0.8 { return .orange }
        return .secondary
    }
}

extension HostHealth {
    var title: String {
        switch self {
        case .ok: "OK"
        case .failing(let count): "\(count) failing"
        case .unreachable: "Unreachable"
        case .rebooting: "Rebooting"
        case .unknown: "Unknown"
        }
    }

    var symbol: String {
        switch self {
        case .ok: "checkmark.circle.fill"
        case .failing: "exclamationmark.triangle.fill"
        case .unreachable: "xmark.octagon.fill"
        case .rebooting: "arrow.clockwise"
        case .unknown: "questionmark.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .ok: .green
        case .failing: .orange
        case .unreachable: .red
        case .rebooting, .unknown: .gray
        }
    }
}
