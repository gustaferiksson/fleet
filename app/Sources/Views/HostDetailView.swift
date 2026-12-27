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
    @State private var isEditing = false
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
            Section {
                VStack(spacing: 4) {
                    DevicePhoto(model: store.model(of: current), health: store.health(of: current))
                        .frame(width: 220, height: 112)
                        .padding(.bottom, 8)
                    Text(host.name)
                        .font(.title.bold())
                    if let status {
                        Text("\(status.shortOS), up \(Duration.seconds(Date.now.timeIntervalSince(status.bootTime)).formatted(.units(allowed: [.days, .hours, .minutes], width: .narrow, maximumUnitCount: 1)))")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            }

            if let status {
                if store.reboots[host.name] != nil || rebootError != nil {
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
                    }
                }

                Section {
                    HostGauges(status: status)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets())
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

                Section {
                    DisclosureGroup("Details") {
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
                }
            }
        }
        .formStyle(.grouped)
        .backdrop()
        .searchable(text: $query, prompt: "Name or image")
        #if os(iOS)
        .listSectionSpacing(12)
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
        .confirmationDialog("Reboot \(host.name)?", isPresented: $isConfirmingReboot, titleVisibility: .visible) {
            Button("Reboot", role: .destructive) { Task { await reboot() } }
        } message: {
            Text("Every service on it stops until it is back.")
        }
        .overlay {
            if status == nil {
                if let error {
                    ContentUnavailableView {
                        Label(current.quiet == true ? "Asleep" : "Unreachable", systemImage: current.quiet == true ? "moon.zzz" : "network.slash")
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
        .toolbarTitleDisplayMode(.inline)
        .toolbar(removing: .title)
        .task(id: store.reboots[host.name]?.bootId) {
            guard let bootId = store.reboots[host.name]?.bootId else {
                await load()
                return
            }
            await waitForBoot(after: bootId)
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

struct HostGauges: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .title3) private var diameter = 60
    let status: HostStatus

    var body: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))

        layout {
            ForEach(metrics, id: \.name) { metric in
                Gauge(value: min(max(metric.fraction, 0), 1)) {
                    VStack(spacing: 2) {
                        Text(metric.name)
                            .font(.footnote.weight(.semibold))
                        Text(metric.detail)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .minimumScaleFactor(0.8)
                    }
                    .lineLimit(1)
                } currentValueLabel: {
                    Text((metric.fraction * 100).formatted(.number.precision(.fractionLength(0))))
                        .font(.title3.bold())
                }
                .gaugeStyle(ArcGaugeStyle(diameter: diameter))
                .tint(Color.usage(metric.fraction))
                .monospacedDigit()
                .padding(.vertical, 16)
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity)
                #if os(iOS)
                .background(Color.card, in: .rect(cornerRadius: 26))
                #endif
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(metric.name), \(metric.detail)")
                .accessibilityValue(metric.fraction.formatted(.percent.precision(.fractionLength(0))))
            }
        }
    }

    private var metrics: [(name: String, detail: String, fraction: Double)] {
        let cpu = status.cpu.map { ("CPU", "\($0.cores) \($0.cores == 1 ? "core" : "cores")", $0.percent / 100) }
        return [cpu].compactMap(\.self) + [
            ("Memory", amount(status.memory.usedBytes, of: status.memory.totalBytes, style: .memory), Double(status.memory.usedBytes) / Double(max(status.memory.totalBytes, 1))),
            ("Disk", amount(status.disk.usedBytes, of: status.disk.totalBytes, style: .file), Double(status.disk.usedBytes) / Double(max(status.disk.totalBytes, 1))),
        ]
    }

    private func amount(_ used: Int64, of total: Int64, style: ByteCountFormatStyle.Style) -> String {
        let used = used.formatted(.byteCount(style: style))
        let total = total.formatted(.byteCount(style: style))
        guard let unit = total.split(whereSeparator: \.isWhitespace).last, used.hasSuffix(unit) else { return "\(used) of \(total)" }
        return "\(used.dropLast(unit.count).trimmingCharacters(in: .whitespaces)) of \(total)"
    }
}

struct ArcGaugeStyle: GaugeStyle {
    let diameter: CGFloat

    func makeBody(configuration: Configuration) -> some View {
        let stroke = StrokeStyle(lineWidth: 7, lineCap: .round)

        VStack(spacing: 8) {
            ZStack {
                Circle()
                    .trim(from: 0, to: 0.75)
                    .stroke(.quaternary, style: stroke)
                Circle()
                    .trim(from: 0, to: 0.75 * configuration.value)
                    .stroke(.tint, style: stroke)
            }
            .rotationEffect(.degrees(135))
            .frame(width: diameter, height: diameter)
            .overlay { configuration.currentValueLabel }

            configuration.label
        }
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
