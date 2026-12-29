import LocalAuthentication
import SwiftUI

enum ServiceFilter: String, CaseIterable, Identifiable {
    case important, containers, yours, system, all

    var id: Self { self }

    var title: String {
        self == .yours ? "Your Services" : rawValue.capitalized
    }

    func includes(_ service: Service) -> Bool {
        switch self {
        case .important: service.resolvedGroup != .system || service.state == .failed || service.restarts >= 3
        case .containers: service.resolvedGroup == .containers
        case .yours: service.resolvedGroup == .services
        case .system: service.resolvedGroup == .system
        case .all: true
        }
    }
}

struct HostDetailView: View {
    @Environment(HostStore.self) private var store
    let host: Host
    @State private var status: HostStatus?
    @State private var approvals: Approvals?
    @State private var error: String?
    @State private var isEditing = false
    @State private var shownMetric: Metric?
    @State private var isConfirmingReboot = false
    @State private var isRequestingReboot = false
    @State private var rebootError: String?
    @State private var query = ""
    @AppStorage private var filter: ServiceFilter

    init(host: Host, status: HostStatus? = nil) {
        self.host = host
        _status = State(initialValue: status)
        _filter = AppStorage(wrappedValue: .important, "serviceFilter.\(host.spkiId)")
    }

    var body: some View {
        let summary = store.summary(of: current)

        ScrollView {
            GlassEffectContainer(spacing: 0) {
                VStack(spacing: 14) {
                    VStack(spacing: 4) {
                        DevicePhoto(model: summary.model, health: summary.health, scale: 1.85)
                            .padding(.bottom, 8)
                        Text(current.displayName)
                            .font(.title.bold())
                            .multilineTextAlignment(.center)
                        HostIssue(summary: summary)
                        if let status {
                            Text("\(status.shortOS), up \(Duration.seconds(Date.now.timeIntervalSince(status.bootTime)).formatted(.units(allowed: [.days, .hours, .minutes], width: .narrow, maximumUnitCount: 1)))")
                                .font(.subheadline)
                                .opacity(0.85)
                        }
                    }
                    .padding(.top, 12)

                    if store.reboots[host.name] != nil {
                        ProgressView("Waiting for \(current.displayName) to come back.")
                    }
                    if let rebootError {
                        Text(rebootError)
                            .foregroundStyle(Color(.alarm))
                    }

                    if let approvals {
                        if !approvals.trusted {
                            Text("To answer this Mac\u{2019}s dialogs here, turn on fleet on the Mac under System Settings, Privacy & Security, Accessibility.")
                                .font(.subheadline)
                                .multilineTextAlignment(.center)
                        } else if approvals.locked {
                            Text("Locked, so its dialogs can\u{2019}t be answered here.")
                                .font(.subheadline)
                                .opacity(0.85)
                        }
                        ForEach(approvals.dialogs) { ApprovalCard(host: current, dialog: $0) { await loadApprovals() } }
                    }

                    if let status {
                        HostMetrics(status: status, trace: store.traces[host.id]) { shownMetric = $0 }
                        services(of: status)
                        details(of: status)
                    } else if let error {
                        if summary.health != .offline, let lastSeen = summary.lastSeenText { Text(lastSeen) }
                        Text(error)
                            .font(.subheadline)
                            .multilineTextAlignment(.center)
                            .opacity(0.85)
                        Button("Try Again") { Task { await load() } }
                            .buttonStyle(.glass)
                    } else if store.reboots[host.name] == nil {
                        ProgressView()
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 32)
                .frame(maxWidth: 680)
            }
            .frame(maxWidth: .infinity)
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .backdrop()
        .searchable(text: $query, prompt: "Name or image")
        #if os(iOS)
        .searchToolbarBehavior(.minimize)
        #endif
        .toolbar {
            #if os(iOS)
            DefaultToolbarItem(kind: .search, placement: .topBarTrailing)
            #endif
            ToolbarItem(placement: .primaryAction) {
                Menu("More", systemImage: "ellipsis") {
                    Button("Edit", systemImage: "slider.horizontal.3") { isEditing = true }
                    Button("Reboot", systemImage: "restart", role: .destructive) { isConfirmingReboot = true }
                        .disabled(status == nil || isRequestingReboot || store.reboots[host.name] != nil)
                }
                .menuIndicator(.hidden)
            }
        }
        .sheet(isPresented: $isEditing) { HostEditView(host: current) }
        .sheet(item: $shownMetric) { MetricView(host: current, metric: $0) }
        .confirmationDialog("Reboot \(current.displayName)?", isPresented: $isConfirmingReboot, titleVisibility: .visible) {
            Button("Reboot", role: .destructive) { Task { await reboot() } }
        } message: {
            Text("Every service on it stops until it is back.")
        }
        .navigationTitle(current.displayName)
        .toolbarTitleDisplayMode(.inline)
        .toolbar(removing: .title)
        .task(id: store.reboots[host.name]?.bootId) {
            guard let bootId = store.reboots[host.name]?.bootId else {
                await load()
                return
            }
            await waitForBoot(after: bootId)
        }
        .task(id: status?.needsApproval != nil) {
            while status?.needsApproval != nil, !Task.isCancelled {
                await loadApprovals()
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .refreshable { await load() }
    }

    private var current: Host {
        store.hosts.first { $0.id == host.id } ?? host
    }

    @ViewBuilder
    private func services(of status: HostStatus) -> some View {
        let visible = status.services.filter { service in
            filter.includes(service) && (query.isEmpty
                || service.id.localizedStandardContains(query)
                || service.image?.localizedStandardContains(query) == true)
        }
        let hiddenFailing = status.services.count { $0.state == .failed } - visible.count { $0.state == .failed }
        let failing = visible.filter { $0.state == .failed }
        let healthy = visible.filter { $0.state != .failed }
        let containers = healthy.filter { $0.resolvedGroup == .containers }
        let loose = containers.filter { $0.pod == nil }
        let pods = Dictionary(grouping: containers.filter { $0.pod != nil }) { $0.pod ?? "" }.sorted { $0.key < $1.key }
        let own = healthy.filter { $0.resolvedGroup == .services }
        let system = healthy.filter { $0.resolvedGroup == .system }

        HStack {
            Text("Services")
                .font(.title3.bold())
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Menu {
                Picker("Services", selection: $filter) {
                    ForEach(ServiceFilter.allCases) { filter in
                        Text(filter.title).tag(filter)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            } label: {
                HStack(spacing: 4) {
                    Text(filter.title)
                    Image(systemName: "chevron.up.chevron.down")
                        .imageScale(.small)
                }
                .font(.subheadline.weight(.medium))
                .frame(minHeight: 44)
                .contentShape(.rect)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
        }
        .padding(.horizontal, 4)

        if hiddenFailing > 0 {
            Button {
                filter = .all
                query = ""
            } label: {
                HStack {
                    Label {
                        Text("\(hiddenFailing) failing hidden")
                    } icon: {
                        Image(systemName: Service.State.failed.symbol)
                            .foregroundStyle(Service.State.failed.color)
                    }
                    Spacer()
                    Text("Show All")
                        .fontWeight(.semibold)
                }
                .padding(16)
                .glassCard()
                .contentShape(.rect(cornerRadius: 24))
            }
            .buttonStyle(.plain)
        }

        serviceGroup("Failing", failing)
        serviceGroup("Containers", loose)
        ForEach(pods, id: \.key) { serviceGroup($0.key, $0.value, isPod: true) }
        serviceGroup("Your Services", own)
        serviceGroup("System", system)

        if visible.isEmpty, hiddenFailing == 0 {
            Text(query.isEmpty ? "No services" : "No services match \u{201C}\(query)\u{201D}")
                .padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private func serviceGroup(_ title: String, _ services: [Service], isPod: Bool = false) -> some View {
        if !services.isEmpty {
            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text(title)
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    if isPod {
                        Text("\(services.count)")
                            .monospacedDigit()
                    }
                }
                .font(.subheadline.weight(.medium))
                .opacity(0.86)
                .padding(.horizontal, 16)

                VStack(spacing: 0) {
                    ForEach(services) { service in
                        NavigationLink(value: Route.service(host, service)) {
                            ServiceRow(service: service, pod: isPod ? title : nil, showsKind: filter == .all || !query.isEmpty)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 13)
                                .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .overlay(alignment: .top) {
                            if service.id != services.first?.id {
                                Divider()
                                    .padding(.leading, 48)
                            }
                        }
                    }
                }
                .glassCard()
            }
        }
    }

    private func details(of status: HostStatus) -> some View {
        DisclosureGroup {
            VStack(spacing: 12) {
                LabeledContent("OS", value: status.os)
                if let model = store.model(of: current)?.title ?? status.model {
                    LabeledContent("Device", value: model)
                }
                LabeledContent("Load", value: status.load1.formatted(.number.precision(.fractionLength(2))))
                LabeledContent("Fleet Agent", value: status.version)
                LabeledContent("Booted", value: status.bootTime.formatted(date: .abbreviated, time: .shortened))
                LabeledContent("Address") {
                    Text(host.address)
                        .textSelection(.enabled)
                }
                LabeledContent("Key Set", value: "Version \(status.keysetVersion)")
            }
            .foregroundStyle(.primary, .primary.opacity(0.85))
            .padding(.top, 14)
        } label: {
            Text("Details")
                .foregroundStyle(.primary)
        }
        .tint(.primary)
        .padding(16)
        .glassCard()
    }

    private func reboot() async {
        guard let bootId = status?.bootId else { return }

        isRequestingReboot = true
        rebootError = nil
        defer { isRequestingReboot = false }

        do {
            let key = try await store.actionKey(reason: "Reboot \(current.displayName).")
            try await AgentClient(address: host.address, spkiId: host.spkiId).reboot(signedBy: key)
            store.reboots[host.name] = PendingReboot(bootId: bootId, deadline: .now + 600)
        } catch let error as LAError where [.userCancel, .appCancel, .systemCancel].contains(error.code) {
            return
        } catch {
            rebootError = error.localizedDescription
        }
    }

    private func waitForBoot(after bootId: String) async {
        let client = AgentClient(address: host.address, spkiId: host.spkiId)
        let deadline = ContinuousClock.now + .seconds(600)

        while ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            guard let status = try? await client.status(signedBy: store.readKey()), status.bootId != bootId else { continue }

            self.status = status
            error = nil
            store.reboots[host.name] = nil
            // Clearing the reboot cancels this task, and a cancelled refresh leaves the list on "Rebooting".
            Task { await store.refresh() }
            return
        }

        store.reboots[host.name] = nil
        rebootError = "\(current.displayName) did not come back within 10 minutes."
    }

    private func loadApprovals() async {
        guard let approvals = try? await AgentClient(address: host.address, spkiId: host.spkiId).approvals(signedBy: store.readKey()) else { return }
        self.approvals = approvals
        if approvals.dialogs.isEmpty, store.health(of: current) == .needsApproval { await store.refresh() }
    }

    private func load() async {
        do {
            let status = try await AgentClient(address: host.address, spkiId: host.spkiId).status(signedBy: store.readKey())
            self.status = status
            error = nil
            await store.catchUp(host, reportedVersion: status.keysetVersion)
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }
}

struct HostMetrics: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let status: HostStatus
    let trace: MetricTrace?
    let open: (Metric) -> Void

    var body: some View {
        let layout = typeSize >= .xxLarge ? AnyLayout(VStackLayout(spacing: 8)) : AnyLayout(HStackLayout(alignment: .top, spacing: 8))

        layout {
            ForEach(readings, id: \.metric) { reading in
                Button { open(reading.metric) } label: {
                    VStack(spacing: 5) {
                        Text(reading.metric.title)
                            .font(.footnote.weight(.medium))
                            .opacity(0.86)
                        Text(reading.fraction, format: .percent.precision(.fractionLength(0)))
                            .font(.title2.bold())
                            .monospacedDigit()
                            .foregroundStyle(reading.metric == .disk && reading.fraction >= 0.9 ? Color(.alarm) : .primary)
                        Sparkline(values: trace?.values[reading.metric] ?? [], current: reading.fraction)
                            .frame(height: 36)
                        Text(reading.detail)
                            .font(.caption)
                            .monospacedDigit()
                            .multilineTextAlignment(.center)
                            .opacity(0.86)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 14)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .glassCard()
                    .contentShape(.rect(cornerRadius: 24))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(reading.metric.title), \(reading.detail)")
                .accessibilityValue(reading.fraction.formatted(.percent.precision(.fractionLength(0))))
                .accessibilityHint("Shows a graph")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var readings: [(metric: Metric, detail: String, fraction: Double)] {
        let cpu = status.cpu.map { (Metric.cpu, "\($0.cores) \($0.cores == 1 ? "core" : "cores")", $0.percent / 100) }
        return [cpu].compactMap(\.self) + [
            (.memory, amount(status.memory.usedBytes, of: status.memory.totalBytes, style: .memory), Double(status.memory.usedBytes) / Double(max(status.memory.totalBytes, 1))),
            (.disk, amount(status.disk.usedBytes, of: status.disk.totalBytes, style: .file), Double(status.disk.usedBytes) / Double(max(status.disk.totalBytes, 1))),
        ]
    }

    private func amount(_ used: Int64, of total: Int64, style: ByteCountFormatStyle.Style) -> String {
        let used = used.formatted(.byteCount(style: style))
        let total = total.formatted(.byteCount(style: style))
        guard let unit = total.split(whereSeparator: \.isWhitespace).last, used.hasSuffix(unit) else { return "\(used) of \(total)" }
        return "\(used.dropLast(unit.count).trimmingCharacters(in: .whitespaces)) of \(total)"
    }
}

struct ServiceRow: View {
    let service: Service
    let pod: String?
    let showsKind: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: service.state.symbol)
                .foregroundStyle(service.state.color)

            VStack(alignment: .leading, spacing: 2) {
                if showsKind {
                    Text("\(name)  \(Text(service.kind.rawValue).font(.caption).foregroundStyle(.secondary))")
                } else {
                    Text(name)
                }
                if imageName != nil || service.restarts > 0 {
                    HStack(spacing: 12) {
                        if let imageName {
                            Text(imageName)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        if service.restarts > 0 {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.clockwise")
                                Text("\(service.restarts)")
                                    .monospacedDigit()
                            }
                            .fixedSize()
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("\(service.restarts) \(service.restarts == 1 ? "restart" : "restarts")")
                        }
                    }
                    .font(.footnote)
                    .opacity(0.85)
                }
            }

            Spacer()

            if let since = service.since {
                Text(Duration.seconds(Date.now.timeIntervalSince(since)).formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 1)))
                    .font(.footnote)
                    .monospacedDigit()
                    .opacity(0.85)
            }

            Image(systemName: "chevron.right")
                .font(.caption.bold())
                .opacity(0.6)
                .accessibilityHidden(true)
        }
    }

    private var name: String {
        guard let pod, service.name.hasPrefix("\(pod)-") else { return service.name }
        return String(service.name.dropFirst(pod.count + 1))
    }

    private var imageName: String? {
        guard let image = service.image else { return nil }

        let last = image.split(separator: "/").last.map(String.init) ?? image
        let reference = last.split(separator: "@").first.map(String.init) ?? last
        let repository = reference.split(separator: ":").first.map(String.init) ?? reference
        return repository == service.name ? nil : reference
    }
}
