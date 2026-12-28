import SwiftUI

enum Route: Hashable {
    case host(Host)
    case service(Host, Service)
    case logs(Host, service: String)
    case history
}

struct HostsView: View {
    @Binding var demo: HostStore?
    @Environment(HostStore.self) private var store
    @State private var path: [Route] = []
    @State private var column = NavigationSplitViewColumn.sidebar
    @State private var windowSize: CGSize?
    @State private var isEnrolling = false
    @State private var isShowingSettings = false
    @State private var editing: Host?
    @State private var columns = 2
    @State private var error: String?
    @FocusState private var focusedHost: Host.ID?
    @AppStorage("groupsByTag") private var groupsByTag = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.horizontalSizeClass) private var sizeClass
    #if os(iOS)
    @Environment(\.scenePhase) private var scenePhase
    @State private var update: AppUpdate?
    #endif

    var body: some View {
        navigation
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

    @ViewBuilder
    private var navigation: some View {
        #if os(macOS)
        NavigationStack(path: $path) {
            hostList
                .navigationDestination(for: Route.self, destination: destination)
        }
        #else
        NavigationSplitView(preferredCompactColumn: $column) {
            hostList
                .navigationSplitViewColumnWidth(min: 340, ideal: 380, max: 420)
                // The sidebar material dims secondary text below a readable contrast.
                .environment(\.backgroundMaterial, nil)
        } detail: {
            NavigationStack(path: Binding { Array(path.dropFirst()) } set: { path = path.prefix(1) + $0 }) {
                Group {
                    if let first = path.first {
                        destination(first)
                            .id(first)
                    } else {
                        ContentUnavailableView("No Host Selected", image: "server-rack")
                            .opacity(store.hosts.isEmpty ? 0 : 1)
                            .backdrop()
                    }
                }
                .navigationDestination(for: Route.self, destination: destination)
            }
        }
        .navigationSplitViewStyle(.balanced)
        .environment(\.backdropSize, windowSize)
        .onGeometryChange(for: CGSize.self) { proxy in
            let insets = proxy.safeAreaInsets
            return CGSize(width: proxy.size.width + insets.leading + insets.trailing, height: proxy.size.height + insets.top + insets.bottom)
        } action: { windowSize = $0 }
        #endif
    }

    @ViewBuilder
    private func destination(_ route: Route) -> some View {
        switch route {
        case .host(let host): HostDetailView(host: host)
        case .service(let host, let service): ServiceDetailView(host: host, service: service)
        case .logs(let host, let service): LogsView(host: host, service: service)
        case .history: HistoryView()
        }
    }

    private var hostList: some View {
        ScrollView {
            if !store.hosts.isEmpty {
                VStack(alignment: .leading, spacing: 26) {
                    VStack(alignment: .leading, spacing: 12) {
                        #if os(macOS)
                        Text("Hosts")
                            .font(.largeTitle.bold())
                        #endif
                        FleetSummary(
                            hosts: store.hosts.map { ($0.displayName, store.health(of: $0)) },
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
                            let small = group.hosts.filter { store.smallHosts.contains($0.id) }
                            let large = group.hosts.filter { !small.contains($0) }
                            ForEach([large, small].filter { !$0.isEmpty }, id: \.first?.id) { grid(of: $0) }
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
                    Label("No Hosts", image: "server-rack")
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
        // With keyboard navigation on, macOS focuses the first host when the window opens.
        .onChange(of: focusedHost) {
            if NSApp.currentEvent?.type != .keyDown { focusedHost = nil }
        }
        #endif
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button("Settings", systemImage: "gearshape") { isShowingSettings = true }
            }
            #if os(macOS)
            ToolbarSpacer(.flexible)
            #endif
            ToolbarItem(placement: .primaryAction) {
                Button("History", systemImage: "clock.arrow.circlepath") { show([.history]) }
            }
            if !store.isDemo {
                ToolbarItem(placement: .primaryAction) {
                    Button("Enroll Host", systemImage: "plus") { isEnrolling = true }
                }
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
        Dictionary(grouping: store.hosts) { host in (groupsByTag ? store.readings[host.name]?.status?.tagGroup : nil) ?? host.group ?? "" }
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
        let isSelected = if case .host(let shown) = path.first { sizeClass == .regular && shown.id == host.id } else { false }
        let isSmall = store.smallHosts.contains(host.id)
        return Button { show([.host(host)]) } label: {
            HostTile(summary: store.summary(of: host), isWide: isWide, isSmall: isSmall)
                .overlay {
                    RoundedRectangle(cornerRadius: isSmall ? 20 : 26)
                        .strokeBorder(.tint, lineWidth: isSelected ? 2 : 0)
                }
        }
        .buttonStyle(.plain)
        .focused($focusedHost, equals: host.id)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .contextMenu {
            Button(isSmall ? "Large Card" : "Small Card", systemImage: isSmall ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left") {
                withAnimation { store.toggleCardSize(of: host) }
            }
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
        show([.host(host)] + (link.service.map { [.logs(host, service: $0)] } ?? []))
    }

    private func show(_ routes: [Route]) {
        path = routes
        column = .detail
    }

    private func closeRemovedHosts() {
        path.removeAll { route in
            switch route {
            case .host(let host), .service(let host, _), .logs(let host, _): !store.hosts.contains { $0.id == host.id }
            case .history: false
            }
        }
        if path.isEmpty { column = .sidebar }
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

                HStack {
                    Text("\(hosts.count) \(hosts.count == 1 ? "host" : "hosts")")
                    Spacer()
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        if let checked = checked(at: context.date) { Text(checked) }
                    }
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func checked(at date: Date) -> String? {
        guard let checkedAt else { return nil }

        let elapsed = date.timeIntervalSince(checkedAt)
        return elapsed < 5 ? "Checked just now" : "Checked \(Duration.seconds(elapsed).formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 1))) ago"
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
