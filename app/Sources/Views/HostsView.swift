import LocalAuthentication
import SwiftUI
import UniformTypeIdentifiers

enum Route: Hashable {
    case host(Host)
    case service(Host, Service)
    case logs(Host, service: String)
    case history
    case event(HistoryItem)
    case processes(Host, isMac: Bool)
    #if os(iOS)
    case remote(Host, RemoteSession)
    #endif
}

private struct Drag {
    let id: String
    let isGroup: Bool
    var over: String
    var movedAt = Date.distantPast
}

private struct OpenDialog: Identifiable {
    let host: Host
    let dialog: Approvals.Dialog
    var id: String { dialog.id }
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
    @State private var shownDialog: OpenDialog?
    @State private var width: CGFloat = 400
    @State private var troubledGroups: Set<String> = []
    @State private var drag: Drag?
    @State private var isDragging = false
    @State private var error: String?
    @State private var wakeError: String?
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
            // Sheets attached before this would get pull to refresh too.
            .refreshable { await refresh() }
            .sheet(isPresented: $isEnrolling) { EnrollView() }
            .sheet(isPresented: $isShowingSettings) { SettingsView() }
            .sheet(item: $editing) { HostEditView(host: $0) }
            .sheet(item: $shownDialog) { ApprovalSheet(host: $0.host, dialog: $0.dialog) }
            .onChange(of: openDialogs.map(\.id), initial: true) { _, open in
                if !open.contains(where: { $0 == shownDialog?.id }) { shownDialog = openDialogs.first }
            }
            .onChange(of: shownDialog?.id) { _, shown in
                if shown == nil { store.closedDialogs.formUnion(openDialogs.map(\.id)) }
            }
            .alert("Wake Failed", isPresented: .init(get: { wakeError != nil }, set: { if !$0 { wakeError = nil } })) {} message: {
                Text(wakeError ?? "")
            }
            .alert("Could Not Update Watchers", isPresented: .init(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK") {}
            } message: {
                Text(error ?? "")
            }
            .task(id: isInBackground) {
                guard !isInBackground else { return }

                await refresh()
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(store.isConnected ? 30 : 5)) } catch { return }
                    await store.refresh()
                }
            }
            .task(id: isInBackground) {
                while !isInBackground, !Task.isCancelled {
                    await store.refreshApprovals()
                    try? await Task.sleep(for: .seconds(3))
                }
            }
            #if os(iOS)
            .task(id: scenePhase) {
                guard scenePhase == .active, let available = await AppUpdate.available() else { return }
                update = available
            }
            #endif
            .onChange(of: store.openedLink, initial: true) { openLink() }
            .onChange(of: store.hosts) {
                closeRemovedHosts()
                openLink()
            }
    }

    // iOS cuts off requests in the background, and a host then looks like it does not answer.
    private var isInBackground: Bool {
        #if os(iOS)
        scenePhase == .background
        #else
        false
        #endif
    }

    private var openDialogs: [OpenDialog] {
        store.hosts.flatMap { host in
            (store.approvals[host.id]?.dialogs ?? []).filter { !store.closedDialogs.contains($0.id) }.map { OpenDialog(host: host, dialog: $0) }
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
                .navigationSplitViewColumnWidth(min: 340, ideal: 400, max: 420)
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
        case .host(let host):
            let summary = store.summary(of: host)
            HostDetailView(host: host, status: summary.isReporting ? summary.status : nil)
        case .service(let host, let service): ServiceDetailView(host: host, service: service)
        case .logs(let host, let service): LogsView(host: host, service: service)
        case .history: HistoryView()
        case .event(let item): HistoryItemView(item: item)
        case .processes(let host, let isMac): ProcessesView(host: host, isMac: isMac)
        #if os(iOS)
        case .remote(let host, let session): RemoteView(host: host, session: session)
        #endif
        }
    }

    private var hostList: some View {
        ScrollView {
            if !store.hosts.isEmpty {
                // No GlassEffectContainer here: inside one, a dragged card is an empty pane.
                VStack(alignment: .leading, spacing: 16) {
                    notices
                    ForEach(store.hosts) { host in
                        ForEach((store.approvals[host.id]?.dialogs ?? []).filter { $0.isReport != true }) { dialog in
                            ApprovalCard(host: host, dialog: dialog, showsHost: true)
                                .frame(maxWidth: 680)
                        }
                    }
                    cards
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 20)
            }
        }
        .frame(maxWidth: .infinity)
        .scrollEdgeEffectStyle(.soft, for: .top)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .backdrop()
        .overlay {
            if store.hosts.isEmpty {
                ContentUnavailableView {
                    Label("No Hosts", image: "server-rack")
                } description: {
                    if !store.isDemo {
                        Text("Run fleet install on a server, then scan the code it prints.")
                            .foregroundStyle(Color.quiet)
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
        #else
        .toolbarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button("Settings", systemImage: "gearshape") { isShowingSettings = true }
            }
            if !store.hosts.isEmpty {
                ToolbarItem(placement: .principal) { listTitle }
                    .sharedBackgroundVisibility(.hidden)
            }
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
            .glassCard()
        }

        #if os(iOS)
        if let update {
            Link(destination: update.url) {
                Label("Update to Fleet \(update.version)", systemImage: "arrow.down.circle")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .glassCard()
            }
        }
        #endif

        if let delayedWatcher {
            Button { isShowingSettings = true } label: {
                WatcherDelayRow(lastSeen: delayedWatcher.lastSeen, hasPush: store.hasPush)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .glassCard()
            }
            .buttonStyle(.plain)
        }

        if store.needsHostPush || store.watchersLackLists {
            Button { Task { await pushLists() } } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Send Host List")
                        .foregroundStyle(Color.accentColor)
                    Text("Not all of your watchers have the latest hosts and watchers.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .glassCard()
            }
            .buttonStyle(.plain)
        }
    }

    private var groups: [(name: String, hosts: [Host])] {
        Dictionary(grouping: store.hosts) { host in (groupsByTag ? store.readings[host.name]?.status?.tagGroup : nil) ?? host.group ?? "" }
            .map { (name: $0.key, hosts: $0.value) }
            .sorted { left, right in
                guard left.name.isEmpty == right.name.isEmpty else { return left.name.isEmpty }

                let places = [left, right].map { store.groupOrder.firstIndex(of: $0.name) ?? .max }
                guard places[0] == places[1] else { return places[0] < places[1] }

                let isTroubled = troubledGroups.contains(left.name)
                guard isTroubled == troubledGroups.contains(right.name) else { return isTroubled }
                return left.name.localizedStandardCompare(right.name) == .orderedAscending
            }
    }

    private var listTitle: some View {
        let age = Date.now.timeIntervalSince(store.refreshedAt ?? .now)

        return HStack(spacing: 5) {
            if store.hosts.contains(where: { store.health(of: $0) == .offline }) {
                Image(systemName: HostHealth.offline.symbol)
                Text(HostHealth.offline.title)
            } else if age > 120 {
                Image(systemName: "clock")
                Text("Checked \(Duration.seconds(age).formatted(.units(allowed: [.days, .hours, .minutes], width: .narrow, maximumUnitCount: 1))) ago")
            } else {
                Text("Hosts")
            }
        }
        .font(.headline)
        .lineLimit(1)
        .dynamicTypeSize(...DynamicTypeSize.large)
    }

    @ViewBuilder
    private var cards: some View {
        let hosts = groups.flatMap(\.hosts)

        if width >= 1_120, !typeSize.isAccessibilitySize, hosts.count <= Int((width - 28) / 204), store.smallHosts.isDisjoint(with: hosts.map(\.id)) {
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    ForEach(groups, id: \.name) { group in
                        heading(of: group.name)
                            .fixedSize()
                            .onDrop(of: [.host], delegate: groupDrop(on: group.name))
                            .gridCellColumns(group.hosts.count)
                    }
                }
                GridRow {
                    ForEach(groups, id: \.name) { group in
                        ForEach(group.hosts) { host in
                            tile(for: host, in: group.name, peers: hosts, siblings: group.hosts, isWide: false)
                                .frame(minWidth: 0, maxWidth: 340)
                        }
                    }
                }
            }
        } else {
            let columns = typeSize.isAccessibilitySize || width < 372 ? 1 : width < 600 ? 2 : Int(width / 220)
            ForEach(groups, id: \.name) { group in
                VStack(alignment: .leading, spacing: 8) {
                    if !group.name.isEmpty { heading(of: group.name) }
                    let small = group.hosts.filter { store.smallHosts.contains($0.id) }
                    let large = group.hosts.filter { !small.contains($0) }
                    let rows = [large, small].flatMap { hosts in
                        stride(from: 0, to: hosts.count, by: columns).map { Array(hosts[$0..<min($0 + columns, hosts.count)]) }
                    }
                    CardRows(counts: rows.map(\.count), columns: columns) {
                        ForEach(rows.flatMap { row in row.map { (host: $0, row: row) } }, id: \.host.id) { host, row in
                            tile(for: host, in: group.name, peers: row, siblings: small.contains(host) ? small : large, isWide: columns == 2 && row.count == 1)
                        }
                    }
                }
                .opacity(isDragging && drag?.id == group.name ? 0.4 : 1)
                .contentShape(.rect)
                .onDrop(of: [.host], delegate: groupDrop(on: group.name))
            }
        }
    }

    private func heading(of group: String) -> some View {
        Text(group)
            .font(.title3.bold())
            .padding(.horizontal, 4)
            .accessibilityAddTraits(.isHeader)
            .contentShape([.interaction, .dragPreview], .rect(cornerRadius: 8))
            .onDrag { startDrag(of: group, isGroup: true) }
            .onDragChanged { isDragging = $0 }
            .accessibilityActions {
                let names = groups.map(\.name).filter { !$0.isEmpty }
                if let index = names.firstIndex(of: group) {
                    if index > 0 { Button("Move Up") { store.moveGroup(group, to: names[index - 1], in: names) } }
                    if index < names.count - 1 { Button("Move Down") { store.moveGroup(group, to: names[index + 1], in: names) } }
                }
            }
    }

    private func groupDrop(on group: String) -> MoveDrop {
        MoveDrop(isAllowed: drag?.isGroup == true && !group.isEmpty) {
            moveDragged(over: group) { store.moveGroup($0, to: group, in: groups.map(\.name)) }
        }
    }

    private func moveDragged(over target: String, move: (String) -> Void) {
        // While the others make room they slide under the finger, which must not move them back.
        guard let drag, drag.over != target, drag.movedAt.timeIntervalSinceNow < -0.4 else { return }

        self.drag?.over = target
        guard drag.id != target else { return }
        self.drag?.movedAt = .now
        withAnimation { move(drag.id) }
    }

    private func tile(for host: Host, in group: String, peers: [Host], siblings: [Host], isWide: Bool) -> some View {
        let isSelected = if case .host(let shown) = path.first { sizeClass == .regular && shown.id == host.id } else { false }
        let isSmall = store.smallHosts.contains(host.id)
        let hasLaptop = peers.contains { store.model(of: $0) == .macBookPro14 }
        let scale = width >= 1_120 ? 1.29 : width >= 470 ? 1.18 : 1
        return Button { show([.host(host)]) } label: {
            HostTile(
                summary: store.summary(of: host),
                trace: store.traces[host.id],
                isWide: isWide,
                isSmall: isSmall,
                scale: scale,
                photoHeight: (hasLaptop ? 103 : 64) * scale
            )
            .overlay {
                RoundedRectangle(cornerRadius: 24)
                    .strokeBorder(.tint, lineWidth: isSelected ? 2 : 0)
            }
        }
        .buttonStyle(.plain)
        .focused($focusedHost, equals: host.id)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .contextMenu {
            if store.canWake(host) {
                Button("Wake", systemImage: "sun.max") { Task { await wake(host) } }
            }
            Button(isSmall ? "Large Card" : "Small Card", systemImage: isSmall ? "arrow.up.left.and.arrow.down.right" : "arrow.down.right.and.arrow.up.left") {
                // UIKit clips the card to its old shape until the menu has closed, and SwiftUI has no callback for that.
                CATransaction.setCompletionBlock {
                    withAnimation { store.toggleCardSize(of: host) }
                }
            }
            Button("Edit", systemImage: "slider.horizontal.3") { editing = host }
        }
        .opacity(isDragging && drag?.id == host.id ? 0 : 1)
        .contentShape([.interaction, .dragPreview], .rect(cornerRadius: 24))
        #if os(macOS)
        // The picture macOS takes of a glass card lacks the card and the name.
        .onDrag { startDrag(of: host.id) } preview: {
            VStack(spacing: 8) {
                DevicePhoto(model: store.model(of: host), health: store.health(of: host), scale: 1)
                Text(host.displayName)
                    .font(.headline)
            }
            .padding(14)
            .background(Color.card, in: .rect(cornerRadius: 24))
        }
        #else
        .onDrag { startDrag(of: host.id) }
        #endif
        .onDragChanged { isDragging = $0 }
        // A card gets every drag above it, so it also has to take the ones meant for its group.
        .onDrop(of: [.host], delegate: drag?.isGroup == true ? groupDrop(on: group) : MoveDrop(isAllowed: siblings.contains { $0.id == drag?.id }) {
            moveDragged(over: host.id) { store.move($0, to: host.id) }
        })
        .accessibilityActions {
            if let index = siblings.firstIndex(of: host) {
                if index > 0 { Button("Move Up") { store.move(host.id, to: siblings[index - 1].id) } }
                if index < siblings.count - 1 { Button("Move Down") { store.move(host.id, to: siblings[index + 1].id) } }
            }
        }
    }

    private func startDrag(of id: String, isGroup: Bool = false) -> NSItemProvider {
        // SwiftUI calls this again each time the view updates during the drag.
        if drag?.id != id { drag = Drag(id: id, isGroup: isGroup, over: id) }
        return NSItemProvider(item: id as NSString, typeIdentifier: UTType.host.identifier)
    }

    private var delayedWatcher: WatcherSighting? {
        guard let latest = store.watchers.compactMap({ store.sightings[$0.id] }).max(by: { ($0.lastSeen ?? .distantPast) < ($1.lastSeen ?? .distantPast) }) else { return nil }
        guard let lastSeen = latest.lastSeen, lastSeen > latest.checkedAt - 180 else { return latest }
        return nil
    }

    private func refresh() async {
        await store.refresh()
        troubledGroups = Set(groups.filter { $0.hosts.contains { store.health(of: $0).needsAttention } }.map(\.name))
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
            case .host(let host), .service(let host, _), .logs(let host, _), .processes(let host, _): !store.hosts.contains { $0.id == host.id }
            #if os(iOS)
            case .remote(let host, _): !store.hosts.contains { $0.id == host.id }
            #endif
            case .history, .event: false
            }
        }
        if path.isEmpty { column = .sidebar }
    }

    private func wake(_ host: Host) async {
        do {
            try await store.wake(host)
        } catch let error as LAError where [.userCancel, .appCancel, .systemCancel].contains(error.code) {
            return
        } catch {
            wakeError = error.localizedDescription
        }
    }

    private func pushLists() async {
        do {
            try await store.pushLists()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private extension UTType {
    static let host = UTType(exportedAs: "dev.gustaf.fleet.host", conformingTo: .data)
}

private struct MoveDrop: DropDelegate {
    let isAllowed: Bool
    let move: () -> Void

    func validateDrop(info: DropInfo) -> Bool {
        isAllowed
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        move()
        // It has moved already. A cancelled drag flies to its new place on iOS, but to its old one on macOS.
        #if os(macOS)
        return DropProposal(operation: .move)
        #else
        return DropProposal(operation: .cancel)
        #endif
    }

    func performDrop(info: DropInfo) -> Bool {
        true
    }
}

private extension View {
    // iOS 26 does not tell when a drag ends, so there the card stays visible in its place.
    @ViewBuilder
    func onDragChanged(_ action: @escaping (Bool) -> Void) -> some View {
        if #available(iOS 27, *) {
            onDragSessionUpdated { session in
                switch session.phase {
                case .initial, .active: action(true)
                case .ended: action(false)
                default: break
                }
            }
        } else {
            self
        }
    }
}

private struct CardRows: Layout {
    private let spacing: CGFloat = 12
    let counts: [Int]
    let columns: Int

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions().width
        return CGSize(width: width, height: frames(of: subviews, width: width).last?.maxY ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) {
        for (card, frame) in zip(subviews, frames(of: subviews, width: bounds.width)) {
            card.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size))
        }
    }

    private func frames(of cards: Subviews, width: CGFloat) -> [CGRect] {
        counts.reduce(into: []) { frames, count in
            let row = cards[frames.count..<frames.count + count]
            let cardWidth = (width + spacing) / CGFloat(columns == 2 ? count : columns) - spacing
            let height = row.map { $0.sizeThatFits(ProposedViewSize(width: cardWidth, height: nil)).height }.max() ?? 0
            let y = frames.last.map { $0.maxY + spacing } ?? 0
            frames += (0..<count).map { CGRect(x: CGFloat($0) * (cardWidth + spacing), y: y, width: cardWidth, height: height) }
        }
    }
}

struct WatcherDelayRow: View {
    let lastSeen: Date?
    let hasPush: Bool

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 4) {
                Text(hasPush ? "Notifications may be delayed" : "History may have gaps")
                Group {
                    if let lastSeen {
                        Text("Watcher last seen \(Text(lastSeen, format: .relative(presentation: .numeric, unitsStyle: .narrow)))")
                    } else {
                        Text("Watcher not reachable")
                    }
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: hasPush ? "bell.badge.slash" : "clock.badge.exclamationmark")
                .foregroundStyle(.orange)
        }
    }
}
