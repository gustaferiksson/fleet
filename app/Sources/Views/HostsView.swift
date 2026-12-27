import SwiftUI

enum Route: Hashable {
    case host(Host)
    case logs(Host, service: String)
    case history
}

struct HostsView: View {
    @Binding var demo: HostStore?
    @Environment(HostStore.self) private var store
    @State private var path: [Route] = []
    @State private var isEnrolling = false
    @State private var isShowingSettings = false
    @State private var editing: Host?
    @State private var columns = 2
    @State private var error: String?
    @Environment(\.dynamicTypeSize) private var typeSize
    #if os(iOS)
    @Environment(\.scenePhase) private var scenePhase
    @State private var update: AppUpdate?
    #endif

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                if !store.hosts.isEmpty {
                    VStack(alignment: .leading, spacing: 26) {
                        VStack(alignment: .leading, spacing: 12) {
                            #if os(macOS)
                            Text("Hosts")
                                .font(.largeTitle.bold())
                            #endif
                            FleetSummary(
                                hosts: store.hosts.map { ($0.name, store.health(of: $0)) },
                                serviceCount: store.hosts.compactMap { store.readings[$0.name]?.status?.services.count }.reduce(0, +),
                                checkedAt: store.refreshedAt
                            )
                        }
                        .padding(.horizontal, 4)

                        notices

                        ForEach(groups, id: \.name) { group in
                            VStack(alignment: .leading, spacing: 12) {
                                if !group.name.isEmpty {
                                    Text(group.name)
                                        .font(.title3.bold())
                                        .padding(.horizontal, 4)
                                        .accessibilityAddTraits(.isHeader)
                                }
                                grid(of: group.hosts)
                            }
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
                }
            }
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: Int.self) { proxy in
                proxy.size.width < 600 ? 2 : Int(proxy.size.width / 220)
            } action: { columns = $0 }
            .backdrop()
            .overlay {
                if store.hosts.isEmpty {
                    ContentUnavailableView {
                        Label("No Hosts", systemImage: "server.rack")
                    } description: {
                        if !store.isDemo {
                            Text("Run fleet install on a server, then scan the code it prints.")
                        }
                    } actions: {
                        if store.isDemo {
                            Button("Exit Demo") { demo = nil }
                        } else {
                            Button("Enroll Host") { isEnrolling = true }
                                .buttonStyle(.glassProminent)
                                .foregroundStyle(Color.canvas)
                            Button("Try the Demo") { demo = DemoFleet.makeStore() }
                            Link("Setup Guide", destination: SettingsView.setupGuide)
                        }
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
                if !store.isDemo {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Enroll Host", systemImage: "plus") { isEnrolling = true }
                    }
                }
            }
            .sheet(isPresented: $isEnrolling) { EnrollView() }
            .sheet(isPresented: $isShowingSettings) { SettingsView() }
            .sheet(item: $editing) { HostEditView(host: $0) }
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
            .onChange(of: store.hosts) {
                closeRemovedHosts()
                openLink()
            }
        }
    }

    @ViewBuilder
    private var notices: some View {
        if store.isDemo {
            LabeledContent("These hosts are made up.") {
                Button("Exit Demo") { demo = nil }
            }
            .padding(16)
            .background(Color.card, in: .rect(cornerRadius: 26))
        }

        #if os(iOS)
        if let update {
            Link(destination: update.storeURL) {
                Label("Update to Fleet \(update.version)", systemImage: "arrow.down.circle")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .background(Color.card, in: .rect(cornerRadius: 26))
            }
        }
        #endif

        if let delayedWatcher {
            Button { isShowingSettings = true } label: {
                WatcherDelayRow(lastSeen: delayedWatcher.lastSeen, hasPush: store.hasPush)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .background(Color.card, in: .rect(cornerRadius: 26))
            }
            .buttonStyle(.plain)
        }

        if store.needsHostPush {
            Button { Task { await pushHosts() } } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Send Host List")
                        .foregroundStyle(Color.accentColor)
                    Text("Your watchers have an older host list than this device.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .background(Color.card, in: .rect(cornerRadius: 26))
            }
            .buttonStyle(.plain)
        }
    }

    private var groups: [(name: String, hosts: [Host])] {
        Dictionary(grouping: store.hosts) { $0.group ?? "" }
            .map { (name: $0.key, hosts: $0.value) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func grid(of hosts: [Host]) -> some View {
        let columns = typeSize.isAccessibilitySize ? 1 : columns
        let rows = stride(from: 0, to: hosts.count, by: columns).map { Array(hosts[$0..<min($0 + columns, hosts.count)]) }

        return Grid(horizontalSpacing: 12, verticalSpacing: 12) {
            ForEach(rows, id: \.first?.id) { row in
                let isWide = columns == 2 && row.count == 1
                GridRow {
                    ForEach(row) { host in
                        tile(for: host, isWide: isWide)
                            .gridCellColumns(isWide ? 2 : 1)
                    }
                    if !isWide {
                        ForEach(row.count..<columns, id: \.self) { _ in
                            Color.clear
                                .gridCellUnsizedAxes(.vertical)
                        }
                    }
                }
            }
        }
    }

    private func tile(for host: Host, isWide: Bool) -> some View {
        NavigationLink(value: Route.host(host)) {
            HostTile(summary: store.summary(of: host), isWide: isWide)
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Edit", systemImage: "slider.horizontal.3") { editing = host }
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

    private func closeRemovedHosts() {
        path.removeAll { route in
            switch route {
            case .host(let host), .logs(let host, _): !store.hosts.contains { $0.id == host.id }
            case .history: false
            }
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
        let headline = FleetHeadline(hosts: hosts)
        HStack(spacing: 12) {
            Image(systemName: headline.health == .unreachable ? "xmark.circle.fill" : headline.health.symbol)
                .font(.largeTitle)
                .foregroundStyle(headline.health.color)

            VStack(alignment: .leading, spacing: 2) {
                Text(headline.title)
                    .font(.title2.bold())

                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text([counts, checked(at: context.date)].compactMap(\.self).joined(separator: ", "))
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var counts: String {
        let hostCount = "\(hosts.count) \(hosts.count == 1 ? "host" : "hosts")"
        return serviceCount > 0 ? "\(hostCount), \(serviceCount) services" : hostCount
    }

    private func checked(at date: Date) -> String? {
        guard let checkedAt else { return nil }

        let elapsed = date.timeIntervalSince(checkedAt)
        return elapsed < 5 ? "checked just now" : "checked \(Duration.seconds(elapsed).formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 1))) ago"
    }
}

struct WatcherDelayRow: View {
    let lastSeen: Date?
    let hasPush: Bool

    var body: some View {
        Label {
            Text(hasPush ? "Notifications may be delayed" : "History may have gaps")
            if let lastSeen {
                Text("Watcher last seen \(Text(lastSeen, format: .relative(presentation: .numeric, unitsStyle: .narrow)))")
            } else {
                Text("Watcher not reachable")
            }
        } icon: {
            Image(systemName: hasPush ? "bell.badge.slash" : "clock.badge.exclamationmark")
                .foregroundStyle(.orange)
        }
    }
}
