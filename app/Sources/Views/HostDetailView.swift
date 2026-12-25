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
    @State private var error: String?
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
        Form {
            if let status {
                Section {
                    if store.reboots[host.name] != nil {
                        LabeledContent {
                            ProgressView()
                        } label: {
                            Text("Rebooting")
                            Text("Waiting for \(host.name) to come back.")
                        }
                    }
                    if let rebootError {
                        Text(rebootError)
                            .foregroundStyle(.red)
                    }
                    HostMetricsHeader(status: status)
                    DisclosureGroup("Details") {
                        LabeledContent("OS", value: status.os)
                        LabeledContent("Fleet Agent", value: status.version)
                        LabeledContent("Booted", value: status.bootTime.formatted(date: .abbreviated, time: .shortened))
                        LabeledContent("Address") {
                            Text(host.address)
                                .textSelection(.enabled)
                        }
                        LabeledContent("Key Set", value: "Version \(status.keysetVersion)")
                    }
                }

                #if os(iOS)
                Section {
                    HStack(alignment: .firstTextBaseline) {
                        Text("Services")
                            .font(.title3.bold())
                        Spacer()
                        Menu {
                            Picker("Filter", selection: $filter) {
                                ForEach(ServiceFilter.allCases) { filter in
                                    Text(filter.title).tag(filter)
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text(filter.title)
                                Image(systemName: "chevron.up.chevron.down")
                                    .imageScale(.small)
                            }
                            .font(.subheadline.weight(.medium))
                        }
                    }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 8, leading: 4, bottom: 0, trailing: 4))
                }
                #else
                Section {
                    Picker("Services", selection: $filter) {
                        ForEach(ServiceFilter.allCases) { filter in
                            Text(filter.title).tag(filter)
                        }
                    }
                }
                #endif

                services(of: status)
            }
        }
        .formStyle(.grouped)
        #if os(iOS)
        .listSectionSpacing(12)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Name or image")
        #else
        .searchable(text: $query, prompt: "Name or image")
        #endif
        .toolbar {
            if status != nil {
                ToolbarItem(placement: .primaryAction) {
                    Menu("More", systemImage: "ellipsis") {
                        Button("Reboot", systemImage: "restart", role: .destructive) { isConfirmingReboot = true }
                            .disabled(isRequestingReboot || store.reboots[host.name] != nil)
                    }
                    .menuIndicator(.hidden)
                }
            }
        }
        .confirmationDialog("Reboot \(host.name)?", isPresented: $isConfirmingReboot, titleVisibility: .visible) {
            Button("Reboot", role: .destructive) { Task { await reboot() } }
        } message: {
            Text("Every service on it stops until it is back.")
        }
        .overlay {
            if status == nil {
                if let error {
                    ContentUnavailableView {
                        Label("Unreachable", systemImage: "network.slash")
                    } description: {
                        Text(error)
                    } actions: {
                        Button("Try Again") { Task { await load() } }
                    }
                } else {
                    ProgressView()
                }
            }
        }
        .navigationTitle(host.name)
        .task(id: store.reboots[host.name]?.bootId) {
            guard let bootId = store.reboots[host.name]?.bootId else {
                await load()
                return
            }
            await waitForBoot(after: bootId)
        }
        .refreshable { await load() }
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

        if hiddenFailing > 0 {
            Section {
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
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .tint(.primary)
            }
        }

        if !failing.isEmpty {
            Section("Failing") { serviceLinks(failing) }
        }
        if !loose.isEmpty {
            Section("Containers") { serviceLinks(loose) }
        }
        ForEach(pods, id: \.key) { pod, services in
            Section {
                serviceLinks(services, pod: pod)
            } header: {
                HStack {
                    Text(pod)
                    Spacer()
                    Text("\(services.count)")
                        .monospacedDigit()
                }
            }
        }
        if !own.isEmpty {
            Section("Your Services") { serviceLinks(own) }
        }
        if !system.isEmpty {
            Section("System") { serviceLinks(system) }
        }

        if visible.isEmpty && hiddenFailing == 0 {
            Section {
                Text(query.isEmpty ? "No services" : "No services match \u{201C}\(query)\u{201D}")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func serviceLinks(_ services: [Service], pod: String? = nil) -> some View {
        ForEach(services) { service in
            NavigationLink {
                ServiceDetailView(host: host, service: service)
            } label: {
                ServiceRow(service: service, pod: pod, showsKind: filter == .all || !query.isEmpty)
            }
        }
    }

    private func reboot() async {
        guard let bootId = status?.bootId else { return }

        isRequestingReboot = true
        rebootError = nil
        defer { isRequestingReboot = false }

        do {
            let key = try await DeviceKeys.actionKey(reason: "Reboot \(host.name).")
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
            guard let status = try? await client.status(signedBy: DeviceKeys.readKey()), status.bootId != bootId else { continue }

            self.status = status
            error = nil
            store.reboots[host.name] = nil
            return
        }

        store.reboots[host.name] = nil
        rebootError = "\(host.name) did not come back within 10 minutes."
    }

    private func load() async {
        do {
            let status = try await AgentClient(address: host.address, spkiId: host.spkiId).status(signedBy: DeviceKeys.readKey())
            self.status = status
            error = nil
            await store.catchUp(host, reportedVersion: status.keysetVersion)
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }
}

struct HostMetricsHeader: View {
    let status: HostStatus

    private struct Metric: Identifiable {
        let id: String
        let value: String
        let detail: String?
        let fraction: Double?
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline) {
                Text(status.shortOS)
                    .font(.subheadline.weight(.medium))
                Spacer()
                Text("Up \(Duration.seconds(Date.now.timeIntervalSince(status.bootTime)).formatted(.units(allowed: [.days, .hours, .minutes], width: .narrow, maximumUnitCount: 2)))")
                    .font(.footnote)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 24), GridItem(.flexible())], alignment: .leading, spacing: 16) {
                ForEach(metrics) { metric in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(metric.id)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text(metric.value)
                                .monospacedDigit()
                                .foregroundStyle(metric.fraction.map(UsageBar.tint(for:)) ?? .primary)
                        }
                        .font(.footnote)

                        if let fraction = metric.fraction {
                            UsageBar(fraction: fraction)
                        }

                        if let detail = metric.detail {
                            Text(detail)
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var metrics: [Metric] {
        let memory = Double(status.memory.usedBytes) / Double(max(status.memory.totalBytes, 1))
        let disk = Double(status.disk.usedBytes) / Double(max(status.disk.totalBytes, 1))
        let load = status.load1.formatted(.number.precision(.fractionLength(2)))
        let percent = FloatingPointFormatStyle<Double>.Percent.percent.precision(.fractionLength(0))
        let memoryMetric = Metric(
            id: "Memory",
            value: memory.formatted(percent),
            detail: "\(status.memory.usedBytes.formatted(.byteCount(style: .memory))) of \(status.memory.totalBytes.formatted(.byteCount(style: .memory)))",
            fraction: memory
        )
        let diskMetric = Metric(
            id: "Disk",
            value: disk.formatted(percent),
            detail: "\(status.disk.usedBytes.formatted(.byteCount(style: .file))) of \(status.disk.totalBytes.formatted(.byteCount(style: .file)))",
            fraction: disk
        )

        guard let cpu = status.cpu else {
            return [memoryMetric, diskMetric, Metric(id: "Load", value: load, detail: nil, fraction: nil)]
        }

        let perCore = status.load1 / Double(max(cpu.cores, 1))
        return [
            Metric(id: "CPU", value: (cpu.percent / 100).formatted(percent), detail: "\(cpu.cores) \(cpu.cores == 1 ? "core" : "cores")", fraction: cpu.percent / 100),
            memoryMetric,
            Metric(id: "Load", value: load, detail: "\(perCore.formatted(.number.precision(.fractionLength(2)))) per core", fraction: perCore),
            diskMetric,
        ]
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
                    Text("\(name)  \(Text(service.kind.rawValue).font(.caption).foregroundStyle(.tertiary))")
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
                    .foregroundStyle(.secondary)
                }
            }

            Spacer()

            if let since = service.since {
                Text(Duration.seconds(Date.now.timeIntervalSince(since)).formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 1)))
                    .font(.footnote)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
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
