import CryptoKit
import SwiftUI
import Testing
import WidgetKit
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
            try await render(HostsView(demo: .constant(nil)).environment(try enrolledStore()), name: "hosts", style: style)
            UserDefaults.standard.set(Backdrop.none.rawValue, forKey: "backdrop")
            try await render(HostsView(demo: .constant(nil)).environment(try enrolledStore()), name: "hosts-plain", style: style)
            try await render(detail(atlas, status: atlasStatus), name: "detail-plain", style: style)
            UserDefaults.standard.removeObject(forKey: "backdrop")
            try await render(HostsView(demo: .constant(nil)).environment(HostStore(defaults: UserDefaults(suiteName: "snapshots-empty") ?? .standard)), name: "hosts-empty", style: style)
            try await render(MetricView(host: atlas, metric: .cpu, samples: ["day": samples]).environment(try enrolledStore()), name: "metric", style: style, height: 460)
            try await render(HostEditView(host: macbook).environment(try enrolledStore()), name: "host-edit", style: style)
            try await render(detail(atlas, status: atlasStatus), name: "detail-ok", style: style, height: 1400)
            try await render(detail(juno, status: junoStatus), name: "detail-failing", style: style)
            UserDefaults.standard.set(ServiceFilter.containers.rawValue, forKey: "serviceFilter.\(junoFiltered.spkiId)")
            try await render(detail(junoFiltered, status: junoStatus), name: "detail-filtered", style: style)
            try await render(NavigationStack { HistoryView(history: history) }.environment(try enrolledStore()), name: "history", style: style)
            try await render(AddDeviceView().environment(try enrolledStore()), name: "add-device", style: style)
            try await render(SettingsView().environment(try enrolledStore()), name: "settings", style: style)
            try await render(EnrollView().environment(try enrolledStore()), name: "enroll", style: style)
            #if os(iOS)
            try await render(widgets(of: try enrolledStore().widgetEntry), name: "widgets", style: style, height: 760)
            #endif
        }
    }

    #if os(iOS)
    private func widgets(of entry: FleetEntry) -> some View {
        let sizes: [(WidgetFamily, CGFloat, CGFloat)] = [
            (.systemSmall, 158, 158), (.systemMedium, 338, 158), (.systemLarge, 338, 354), (.accessoryRectangular, 160, 72),
        ]
        return VStack(alignment: .leading, spacing: 8) {
            ForEach(sizes, id: \.0) { family, width, height in
                FleetWidgetView(entry: entry, family: family)
                    .padding(family == .accessoryRectangular ? 0 : 16)
                    .frame(width: width, height: height)
                    .background(Color.card, in: .rect(cornerRadius: 26))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.canvas)
    }
    #endif

    private func enrolledStore() throws -> HostStore {
        let defaults = try #require(UserDefaults(suiteName: "snapshots-enrolled"))
        let keySet = try KeySet.first(read: P256.Signing.PrivateKey(), action: P256.Signing.PrivateKey(), label: "iPhone")
        defaults.set(try JSONEncoder().encode(keySet), forKey: "keyset")
        defaults.set(try JSONEncoder().encode([Watcher(name: "atlas", address: "192.0.2.1:7444", spkiId: "snapshot-watcher")]), forKey: "watchers")
        defaults.set(try JSONEncoder().encode([atlas, pi, juno, longHost, macbook]), forKey: "hosts")
        defaults.set(
            try JSONEncoder().encode([
                atlas.name: HostReading(status: atlasStatus, reachedAt: .now, isReachable: true),
                pi.name: HostReading(status: piStatus, reachedAt: .now - 1_500, isReachable: false),
                juno.name: HostReading(status: junoStatus, reachedAt: .now, isReachable: true),
                longHost.name: HostReading(status: longStatus, reachedAt: .now, isReachable: true),
                macbook.name: HostReading(status: macbookStatus, reachedAt: .now - 7_200, isReachable: false),
            ]),
            forKey: "readings"
        )
        defaults.set(Date.now - 15, forKey: "refreshedAt")
        defaults.set([longHost.id], forKey: "smallHosts")
        return HostStore(defaults: defaults)
    }

    private var samples: [MetricSample] {
        (0..<1_440).filter { !(600..<720).contains($0) }.map { minute in
            let load = 14 + 8 * sin(Double(minute) / 120) + 4 * sin(Double(minute) * 1.7) + ((900..<935).contains(minute) ? 45 : 0)
            return MetricSample(time: .now - Double(1_440 - minute) * 60, cpu: load, temperature: 38 + load / 2, memory: 19, disk: 24)
        }
    }

    private var history: FleetHistory {
        let event = { (age: TimeInterval, host: String, kind: String, service: String?, message: String, outage: TimeInterval?) in
            HistoryEvent(time: .now - age, host: host, kind: kind, service: service, message: message, resolved: outage != nil, since: .now - age - (outage ?? 0))
        }
        return FleetHistory(
            items: HistoryItem.items(pushed: [
                event(600, "juno", "service-failed", "backup.service", "backup.service failed", nil),
                event(1_200, "pi", "unreachable", nil, "Unreachable", nil),
                event(90_000, "atlas", "service-failed", "freshrss.service", "freshrss.service recovered", 2),
                event(90_002, "atlas", "service-failed", "freshrss.service", "freshrss.service failed", nil),
                event(200_000, "atlas", "rebooted", nil, "Rebooted", nil),
                event(200_100, "atlas", "watcher-unreachable", nil, "Watcher reachable again", 4_300),
                event(290_000, "juno", "crash-loop", "immich-machine-learning-worker.service", "immich-machine-learning-worker.service is crash looping", nil),
                event(300_000, "old-host", "disk", nil, "Disk 91% full", nil),
            ], remembered: [:]),
            unreached: ["juno"]
        )
    }

    private func detail(_ host: Fleet.Host, status: HostStatus) -> some View {
        NavigationStack {
            HostDetailView(host: host, status: status)
        }
        .environment((try? enrolledStore()) ?? HostStore())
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

private let atlas = Fleet.Host(name: "atlas", address: "192.0.2.1:7443", spkiId: "snapshot-atlas", group: "Home")
private let juno = Fleet.Host(name: "juno", address: "192.0.2.2:7443", spkiId: "snapshot-juno", group: "Off-site")
private let junoFiltered = Fleet.Host(name: "juno", address: "192.0.2.2:7443", spkiId: "snapshot-juno-containers")
private let pi = Fleet.Host(name: "pi", address: "192.0.2.3:7443", spkiId: "snapshot-pi", group: "Home")
private let macbook = Fleet.Host(name: "macbook", address: "192.0.2.5:7443", spkiId: "snapshot-macbook", group: "Laptops", quiet: true, label: "Work laptop")

private let longHost = Fleet.Host(name: "living-room-media-server", address: "192.0.2.4:7443", spkiId: "snapshot-long", group: "Off-site")

private let gigabyte: Int64 = 1_000_000_000
private let gibibyte: Int64 = 1 << 30

private let longStatus = HostStatus(
    name: "living-room-media-server", os: "Fedora IoT 45.20261201.0", model: "NUC11PAHi5", version: "0.1.0", bootId: "b4",
    bootTime: .now - 11_000_000, load1: 0.2, cpu: nil,
    memory: HostStatus.Usage(usedBytes: 29 * gibibyte, totalBytes: 32 * gibibyte),
    disk: HostStatus.Disk(path: "/var", usedBytes: 99 * gigabyte, totalBytes: 100 * gigabyte),
    keysetVersion: 3,
    services: (0..<115).map { service("app-\($0)", since: 3_600) }
        + [service("photoprism-indexer", kind: .systemd, group: .services, state: .failed, since: 600)]
)

private let atlasStatus = HostStatus(
    name: "atlas", os: "Ubuntu 26.04 LTS", model: "ThinkCentre M720q", version: "0.1.0", bootId: "b1",
    bootTime: .now - 150_000, load1: 0.54, cpu: HostStatus.CPU(percent: 12, cores: 4),
    memory: HostStatus.Usage(usedBytes: 6 * gibibyte, totalBytes: 32 * gibibyte),
    disk: HostStatus.Disk(path: "/var", usedBytes: 120 * gigabyte, totalBytes: 500 * gigabyte),
    keysetVersion: 3,
    services: [
        service("caddy", image: "docker.io/library/caddy:latest", since: 150_000),
        service("immich-server", image: "ghcr.io/immich-app/immich-server:release", pod: "immich", since: 150_000, restarts: 1),
        service("immich-machine-learning", image: "ghcr.io/immich-app/immich-machine-learning:release", pod: "immich", since: 150_000),
        service("immich-postgres", image: "docker.io/tensorchord/pgvecto-rs:pg16", pod: "immich", since: 150_000),
        service("paperless", image: "docker.io/paperlessngx/paperless-ngx:latest", since: 7_200),
        service("backup", kind: .systemd, group: .services, since: 3_600),
        service("tailscaled", kind: .systemd, group: .system, since: 150_000),
        service("sshd", kind: .systemd, group: .system, since: 150_000),
        service("systemd-resolved", kind: .systemd, group: .system, since: 150_000),
    ]
)

private let junoStatus = HostStatus(
    name: "juno", os: "openSUSE Leap 16.0", model: "NUC11PAHi5", version: "0.1.0", bootId: "b2",
    bootTime: .now - 864_000, load1: 2.31, cpu: nil,
    memory: HostStatus.Usage(usedBytes: 7 * gibibyte + 100 * (1 << 20), totalBytes: 8 * gibibyte),
    disk: HostStatus.Disk(path: "/", usedBytes: 230 * gigabyte, totalBytes: 250 * gigabyte),
    keysetVersion: 3,
    services: [
        service("nextcloud", image: "docker.io/library/nextcloud:30", since: 300, restarts: 7),
        service("backup", kind: .systemd, group: .services, state: .failed, since: 600, restarts: 3),
        service("gitea", image: "docker.io/gitea/gitea:latest", since: 864_000),
        service("sshd", kind: .systemd, group: .system, since: 864_000),
        service("smartd", kind: .systemd, group: .system, state: .failed, since: 2_000),
    ]
)

private let piStatus = HostStatus(
    name: "pi", os: "Debian GNU/Linux 13 (trixie)", model: "Raspberry Pi Zero 2 W Rev 1.0", version: "0.1.0", bootId: "b3",
    bootTime: .now - 90_000, load1: 0.1, cpu: nil,
    memory: HostStatus.Usage(usedBytes: 1 * gibibyte, totalBytes: 4 * gibibyte),
    disk: HostStatus.Disk(path: "/", usedBytes: 10 * gigabyte, totalBytes: 64 * gigabyte),
    keysetVersion: 3,
    services: []
)

private let macbookStatus = HostStatus(
    name: "macbook", os: "macOS 27.2", model: "Mac15,6", version: "0.1.0", bootId: "b5",
    bootTime: .now - 400_000, load1: 1.8, cpu: HostStatus.CPU(percent: 9, cores: 11),
    memory: HostStatus.Usage(usedBytes: 14 * gibibyte, totalBytes: 18 * gibibyte),
    disk: HostStatus.Disk(path: "/System/Volumes/Data", usedBytes: 300 * gigabyte, totalBytes: 494 * gigabyte),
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
