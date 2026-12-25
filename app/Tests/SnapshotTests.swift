import CryptoKit
import SwiftUI
import Testing
@testable import Fleet

@MainActor
struct SnapshotTests {
    private let directory = URL(filePath: #filePath)
        .deletingLastPathComponent()
        .appending(path: "../build/snapshots")
        .standardized

    @Test func rendersHostsAndHostDetail() async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #if os(macOS)
        try renderAppWindow()
        #endif

        for style in [ColorScheme.light, .dark] {
            try await render(hosts, name: "hosts", style: style)
            try await render(detail(mainframe, status: mainframeStatus), name: "detail-ok", style: style, height: 1400)
            try await render(detail(winston, status: winstonStatus), name: "detail-failing", style: style)
            UserDefaults.standard.set(ServiceFilter.containers.rawValue, forKey: "serviceFilter.\(winstonFiltered.spkiId)")
            try await render(detail(winstonFiltered, status: winstonStatus), name: "detail-filtered", style: style)
            try await render(NavigationStack { HistoryView(history: history) }.environment(try enrolledStore()), name: "history", style: style)
            try await render(AddDeviceView().environment(try enrolledStore()), name: "add-device", style: style)
            try await render(SettingsView().environment(try enrolledStore()), name: "settings", style: style)
            try await render(EnrollView().environment(try enrolledStore()), name: "enroll", style: style)
        }
    }

    private func enrolledStore() throws -> HostStore {
        let defaults = try #require(UserDefaults(suiteName: "snapshots-enrolled"))
        let keySet = try KeySet.first(read: P256.Signing.PrivateKey(), action: P256.Signing.PrivateKey(), label: "iPhone")
        defaults.set(try JSONEncoder().encode(keySet), forKey: "keyset")
        defaults.set(try JSONEncoder().encode([Watcher(name: "mainframe", address: "192.0.2.1:7444", spkiId: "snapshot-watcher", isPrimary: true)]), forKey: "watchers")
        defaults.set(try JSONEncoder().encode([mainframe, winston, pi]), forKey: "hosts")
        return HostStore(defaults: defaults)
    }

    private var history: FleetHistory {
        let event = { (age: TimeInterval, host: String, kind: String, service: String?, message: String, outage: TimeInterval?) in
            HistoryEvent(time: .now - age, host: host, kind: kind, service: service, message: message, resolved: outage != nil, since: .now - age - (outage ?? 0))
        }
        return FleetHistory(
            events: [
                event(600, "winston", "service-failed", "backup.service", "backup.service failed", nil),
                event(1_200, "pi", "unreachable", nil, "Unreachable", nil),
                event(90_000, "mainframe", "service-failed", "transmission.service", "transmission.service recovered", 2),
                event(90_002, "mainframe", "service-failed", "transmission.service", "transmission.service failed", nil),
                event(200_000, "mainframe", "rebooted", nil, "Rebooted", nil),
                event(200_100, "mainframe", "watcher-unreachable", nil, "Watcher reachable again", 4_300),
                event(290_000, "winston", "crash-loop", "immich-machine-learning-worker.service", "immich-machine-learning-worker.service is crash looping", nil),
                event(300_000, "old-host", "disk", nil, "Disk 91% full", nil),
            ],
            unreached: ["winston"]
        )
    }

    private var hosts: some View {
        NavigationStack {
            Form {
                Section {
                    FleetSummary(
                        hosts: [("mainframe", .ok), ("winston", .failing(2)), ("pi", .unreachable)],
                        serviceCount: 42,
                        checkedAt: .now - 15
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
                Section {
                    WatcherDelayRow(lastSeen: .now - 300)
                }
                Section {
                    NavigationLink(value: 0) {
                        HostCard(host: mainframe, health: .ok, status: mainframeStatus, alerts: [], lastSeen: .now - 20)
                    }
                }
                Section {
                    NavigationLink(value: 1) {
                        HostCard(
                            host: winston,
                            health: .failing(2),
                            status: winstonStatus,
                            alerts: [
                                HostAlert(kind: "service-failed", service: "backup.service", detail: nil, since: .now - 600),
                                HostAlert(kind: "crash-loop", service: "nextcloud.service", detail: nil, since: .now - 300),
                            ],
                            lastSeen: .now - 30
                        )
                    }
                }
                Section {
                    NavigationLink(value: 3) {
                        HostCard(host: longHost, health: .failing(1), status: longStatus, alerts: [], lastSeen: .now - 10)
                    }
                }
                Section {
                    NavigationLink(value: 2) {
                        HostCard(host: pi, health: .unreachable, status: piStatus, alerts: [], lastSeen: .now - 1_500)
                    }
                }
            }
            .formStyle(.grouped)
            #if os(iOS)
            .listSectionSpacing(12)
            #endif
            .navigationTitle("Hosts")
            #if os(macOS)
            .toolbar(removing: .title)
            #endif
            .toolbar {
                ToolbarItem(placement: .navigation) {
                    Button("Settings", systemImage: "gearshape") {}
                }
                #if os(macOS)
                ToolbarSpacer(.flexible)
                #endif
                ToolbarItem(placement: .primaryAction) {
                    Button("History", systemImage: "clock.arrow.circlepath") {}
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("Enroll Host", systemImage: "plus") {}
                }
            }
        }
    }

    private func detail(_ host: Fleet.Host, status: HostStatus) -> some View {
        NavigationStack {
            HostDetailView(host: host, status: status)
        }
        .environment(HostStore(defaults: UserDefaults(suiteName: "snapshots") ?? .standard))
    }

    #if os(iOS)
    private func render(_ view: some View, name: String, style: ColorScheme, height: CGFloat = 874) async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: height)
        window.overrideUserInterfaceStyle = style == .dark ? .dark : .light
        window.rootViewController = UIHostingController(rootView: view)
        window.isHidden = false
        defer { window.isHidden = true }

        try await Task.sleep(for: .seconds(1))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        try #require(image.pngData()).write(to: directory.appending(path: "\(name)-\(style == .dark ? "dark" : "light").png"))
    }
    #else
    private func render(_ view: some View, name: String, style: ColorScheme, height: CGFloat = 800) async throws {
        let window = NSWindow(
            contentRect: CGRect(x: -10_000, y: -10_000, width: 480, height: min(height, 1000)),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: style == .dark ? .darkAqua : .aqua)
        window.titlebarAppearsTransparent = true
        let controller = NSHostingController(rootView: view.toolbarBackgroundVisibility(.hidden, for: .windowToolbar))
        controller.sceneBridgingOptions = .all
        window.contentViewController = controller
        window.setContentSize(CGSize(width: 480, height: min(height, 1000)))
        defer { window.close() }

        try await Task.sleep(for: .seconds(1))
        let frame = try #require(window.contentView?.superview)
        let bitmap = try #require(frame.bitmapImageRepForCachingDisplay(in: frame.bounds))
        frame.cacheDisplay(in: frame.bounds, to: bitmap)
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: directory.appending(path: "mac-\(name)-\(style == .dark ? "dark" : "light").png"))
    }

    private func renderAppWindow() throws {
        let window = try #require(NSApp.windows.first { $0.toolbar != nil })
        let frame = try #require(window.contentView?.superview)
        let bitmap = try #require(frame.bitmapImageRepForCachingDisplay(in: frame.bounds))
        frame.cacheDisplay(in: frame.bounds, to: bitmap)
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: directory.appending(path: "mac-app-window.png"))
    }
    #endif
}

private let mainframe = Fleet.Host(name: "mainframe", address: "192.0.2.1:7443", spkiId: "snapshot-mainframe")
private let winston = Fleet.Host(name: "winston", address: "192.0.2.2:7443", spkiId: "snapshot-winston")
private let winstonFiltered = Fleet.Host(name: "winston", address: "192.0.2.2:7443", spkiId: "snapshot-winston-containers")
private let pi = Fleet.Host(name: "pi", address: "192.0.2.3:7443", spkiId: "snapshot-pi")

private let longHost = Fleet.Host(name: "living-room-media-server", address: "192.0.2.4:7443", spkiId: "snapshot-long")

private let gigabyte: Int64 = 1_000_000_000
private let gibibyte: Int64 = 1 << 30

private let longStatus = HostStatus(
    name: "living-room-media-server", os: "Fedora CoreOS 45.20261201.3.2", version: "0.1.0", bootId: "b4",
    bootTime: .now - 11_000_000, load1: 0.2, cpu: nil,
    memory: HostStatus.Usage(usedBytes: 29 * gibibyte, totalBytes: 32 * gibibyte),
    disk: HostStatus.Disk(path: "/var", usedBytes: 99 * gigabyte, totalBytes: 100 * gigabyte),
    keysetVersion: 3,
    services: (0..<115).map { service("app-\($0)", since: 3_600) }
        + [service("photoprism-indexer", kind: .systemd, group: .services, state: .failed, since: 600)]
)

private let mainframeStatus = HostStatus(
    name: "mainframe", os: "Fedora CoreOS 45.20261201.3.2", version: "0.1.0", bootId: "b1",
    bootTime: .now - 150_000, load1: 0.54, cpu: HostStatus.CPU(percent: 12, cores: 4),
    memory: HostStatus.Usage(usedBytes: 6 * gibibyte, totalBytes: 32 * gibibyte),
    disk: HostStatus.Disk(path: "/var", usedBytes: 120 * gigabyte, totalBytes: 500 * gigabyte),
    keysetVersion: 3,
    services: [
        service("glance", image: "docker.io/glanceapp/glance:latest", since: 150_000),
        service("immich-server", image: "ghcr.io/immich-app/immich-server:release", pod: "immich", since: 150_000, restarts: 1),
        service("immich-machine-learning", image: "ghcr.io/immich-app/immich-machine-learning:release", pod: "immich", since: 150_000),
        service("immich-postgres", image: "docker.io/tensorchord/pgvecto-rs:pg16", pod: "immich", since: 150_000),
        service("jellyfin", image: "docker.io/jellyfin/jellyfin:latest", since: 7_200),
        service("backup", kind: .systemd, group: .services, since: 3_600),
        service("tailscaled", kind: .systemd, group: .system, since: 150_000),
        service("sshd", kind: .systemd, group: .system, since: 150_000),
        service("systemd-resolved", kind: .systemd, group: .system, since: 150_000),
    ]
)

private let winstonStatus = HostStatus(
    name: "winston", os: "Debian GNU/Linux 13 (trixie)", version: "0.1.0", bootId: "b2",
    bootTime: .now - 864_000, load1: 2.31, cpu: nil,
    memory: HostStatus.Usage(usedBytes: 7 * gibibyte + 100 * (1 << 20), totalBytes: 8 * gibibyte),
    disk: HostStatus.Disk(path: "/", usedBytes: 230 * gigabyte, totalBytes: 250 * gigabyte),
    keysetVersion: 3,
    services: [
        service("nextcloud", image: "docker.io/library/nextcloud:30", since: 300, restarts: 7),
        service("backup", kind: .systemd, group: .services, state: .failed, since: 600, restarts: 3),
        service("home-assistant", image: "ghcr.io/home-assistant/home-assistant:stable", since: 864_000),
        service("sshd", kind: .systemd, group: .system, since: 864_000),
        service("smartd", kind: .systemd, group: .system, state: .failed, since: 2_000),
    ]
)

private let piStatus = HostStatus(
    name: "pi", os: "macOS 27.2", version: "0.1.0", bootId: "b3",
    bootTime: .now - 90_000, load1: 0.1, cpu: nil,
    memory: HostStatus.Usage(usedBytes: 1 * gibibyte, totalBytes: 4 * gibibyte),
    disk: HostStatus.Disk(path: "/", usedBytes: 10 * gigabyte, totalBytes: 64 * gigabyte),
    keysetVersion: 3,
    services: []
)

private func service(
    _ name: String,
    kind: Service.Kind = .quadlet,
    group: Service.Group = .containers,
    state: Service.State = .running,
    image: String? = nil,
    pod: String? = nil,
    since: TimeInterval,
    restarts: Int = 0
) -> Service {
    Service(id: "\(name).service", kind: kind, state: state, since: .now - since, restarts: restarts, image: image, group: group, pod: pod)
}
