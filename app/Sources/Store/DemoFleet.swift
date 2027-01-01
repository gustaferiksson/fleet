import CryptoKit
import Foundation

class DemoFleet {
    static var shared = DemoFleet()

    private static let hosts = [
        Host(name: "birdhouse", address: "birdhouse.example:7443", spkiId: "demo-birdhouse", group: "Home", device: "pi-zero-2-w", quiet: false),
        Host(name: "juno", address: "juno.example:7443", spkiId: "demo-juno", group: "Home", device: "thinkcentre-m720q", quiet: false),
        Host(name: "studio", address: "studio.example:7443", spkiId: "demo-studio", group: "Office", device: "mac-mini", quiet: false),
        Host(name: "notebook", address: "notebook.example:7443", spkiId: "demo-notebook", group: "Office", device: "macbook-pro-14", quiet: true),
        Host(name: "vega", address: "vega.example:7443", spkiId: "demo-vega", group: "Off-site", device: "thinkcentre-m720q", quiet: false),
    ]

    private let start = Date.now
    private var peers = hosts.map { Peer(name: $0.name, addr: $0.address, spki: $0.spkiId, group: $0.group, device: $0.device, quiet: $0.quiet == true, label: $0.label) }
    private var restarts: [String: Date] = [:]
    private var reboots: [String: Date] = [:]
    private var notifyAfter = 20
    private var wakesAt: Date?
    private var amped = Amped(keepAwake: true, lidClosed: false)
    private var ended: Set<Int> = []
    private var answers: [HostEvent] = []
    private var dialogs = [
        Approvals.Dialog(id: "downloads", app: nil, text: ["\u{201C}node\u{201D} would like to access files in your Downloads folder."], buttons: ["Don\u{2019}t Allow", "Allow"], needsPassword: false),
    ]

    static func makeStore() -> HostStore {
        let suite = "dev.gustaf.fleet.demo"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defaults.removePersistentDomain(forName: suite)
        shared = DemoFleet()

        let watcher = Watcher(name: "vega", address: "watcher.example:7444", spkiId: "demo-watcher", push: false)
        let key = P256.Signing.PrivateKey()
        let keySet = try? KeySet.first(read: key, action: P256.Signing.PrivateKey(), label: deviceName)
        defaults.set(try? JSONEncoder().encode(hosts), forKey: "hosts")
        defaults.set(try? JSONEncoder().encode([watcher]), forKey: "watchers")
        defaults.set(try? JSONEncoder().encode(keySet), forKey: "keyset")
        let asleep = HostReading(status: shared.status(of: "notebook"), reachedAt: shared.start - 9_000, isReachable: false)
        defaults.set(try? JSONEncoder().encode(["notebook": asleep]), forKey: "readings")
        return HostStore(defaults: defaults, demoKey: key)
    }

    func answer(method: String, path: String, host: String, service: String?, range: String?, headers: [String: String], body: Data) throws -> Data {
        guard !isAsleep(host), !isRebooting(host) else { throw URLError(.cannotConnectToHost) }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601

        switch (method, path) {
        case ("GET", "/status"):
            return try encoder.encode(status(of: host))
        case ("GET", "/metrics"):
            return try encoder.encode(samples(of: status(of: host), range: range))
        case ("GET", "/logs"):
            return try logs(of: service ?? "", on: host).reduce(into: Data()) { $0 += try encoder.encode($1) + Data("\n".utf8) }
        case ("POST", "/restart"):
            guard let service = try JSONDecoder().decode([String: String].self, from: body)["service"] else { throw URLError(.badServerResponse) }
            restarts["\(host)/\(service)"] = .now
        case ("GET", "/approvals"):
            return try encoder.encode(Approvals(trusted: true, locked: false, dialogs: dialogs, notifyAfter: notifyAfter))
        case ("PUT", "/approvals"):
            notifyAfter = try JSONDecoder().decode(ApprovalSettings.self, from: body).notifyAfter
        case ("POST", "/approvals"):
            let answer = try JSONDecoder().decode(ApprovalAnswer.self, from: body)
            answers += dialogs.filter { $0.id == answer.id }.map { HostEvent(time: start - 60, kind: "approval", message: $0.text[0], by: deviceName, dialog: $0, answer: answer.button, ended: .now) }
            dialogs.removeAll { $0.id == answer.id }
        case ("GET", "/processes"):
            return try encoder.encode(processes(on: host))
        case ("POST", "/quit"):
            let quit = try JSONDecoder.fleet.decode(QuitRequest.self, from: body)
            // Xcode asks to save first.
            guard quit.pid != 510 || quit.force else { throw AgentError(status: 202, message: "") }
            ended.insert(quit.pid)
        case ("GET", "/amped"):
            guard host == "notebook" else { throw AgentError(status: 404, message: "Amped is not installed") }
            return try encoder.encode(amped)
        case ("PUT", "/amped"):
            let change = try JSONDecoder().decode(AmpedChange.self, from: body)
            amped = Amped(keepAwake: change.keepAwake ?? amped.keepAwake, lidClosed: change.lidClosed ?? amped.lidClosed)
            return try encoder.encode(amped)
        case ("POST", "/wake"):
            wakesAt = .now + 5
        case ("POST", "/awake"):
            break
        case ("POST", "/reboot"):
            reboots[host] = .now
        case ("GET", "/health"):
            return try encoder.encode(WatcherHealth(name: "vega", lastPoll: .now, push: false))
        case ("GET", "/hosts"):
            return try encoder.encode(peers.map(watched))
        case ("PUT", "/hosts"):
            peers = try JSONDecoder().decode([Peer].self, from: body)
        case ("GET", "/history"):
            return try host == "watcher" ? encoder.encode(history) : encoder.encode(events(on: host))
        case ("PUT", "/keyset"), ("PUT", "/watchers"):
            break
        default:
            throw URLError(.unsupportedURL)
        }
        return Data()
    }

    func nextLogLine(of service: String, on host: String) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let message = messages(of: service, on: host).randomElement() ?? ""
        return try encoder.encode(LogLine(time: .now, priority: 6, message: message)) + Data("\n".utf8)
    }

    private func isAsleep(_ host: String) -> Bool {
        host == "notebook" && wakesAt ?? .distantFuture > .now
    }

    private func isRebooting(_ host: String) -> Bool {
        reboots[host].map { $0 > .now - 8 } ?? false
    }

    private func isFailing(_ service: String, on host: String) -> Bool {
        host == "juno" && service == "backup.service" && restarts["juno/backup.service"] == nil && reboots["juno"] == nil
    }

    private func watched(_ peer: Peer) -> WatchedHost {
        let alerts = if isFailing("backup.service", on: peer.name) {
            [HostAlert(kind: "service-failed", service: "backup.service", detail: nil, since: start - 1_260)]
        } else if peer.name == "studio", !dialogs.isEmpty {
            [HostAlert(kind: "needs-approval", service: nil, detail: nil, since: start - 60)]
        } else {
            [HostAlert]()
        }
        let state: WatchedHost.State = if isAsleep(peer.name) { .asleep } else if isRebooting(peer.name) { .rebooting } else { alerts.isEmpty ? .ok : .degraded }
        let lastSeen = isAsleep(peer.name) ? start - 9_000 : .now

        return WatchedHost(name: peer.name, addr: peer.addr, spki: peer.spki, group: peer.group, device: peer.device, quiet: peer.quiet, label: peer.label ?? "", state: state, lastSeen: lastSeen, alerts: alerts)
    }

    private var history: [HistoryEvent] {
        let past = [
            HistoryEvent(time: start - 260_000, host: "vega", kind: "rebooted", service: nil, message: "Rebooted", resolved: false, since: start - 260_000),
            HistoryEvent(time: start - 97_000, host: "birdhouse", kind: "unreachable", service: nil, message: "Unreachable", resolved: false, since: start - 97_000),
            HistoryEvent(time: start - 96_400, host: "birdhouse", kind: "unreachable", service: nil, message: "Reachable again", resolved: true, since: start - 97_000),
            HistoryEvent(time: start - 1_260, host: "juno", kind: "service-failed", service: "backup.service", message: "backup.service failed", resolved: false, since: start - 1_260),
        ]
        let recovery = (restarts["juno/backup.service"] ?? reboots["juno"]).map {
            HistoryEvent(time: $0, host: "juno", kind: "service-failed", service: "backup.service", message: "backup.service recovered", resolved: true, since: start - 1_260)
        }
        let rebooted = reboots.map { host, time in
            HistoryEvent(time: time, host: host, kind: "rebooted", service: nil, message: "Rebooted", resolved: false, since: time)
        }
        return past + [recovery].compactMap(\.self) + rebooted
    }

    private func events(on host: String) -> [HostEvent] {
        switch host {
        case "studio":
            let crash = Approvals.Dialog(id: "crash", app: nil, text: ["Notes quit unexpectedly.", "Click Report\u{2026} to see more detailed information and send a report to Apple."], buttons: ["Ignore", "Report\u{2026}"], needsPassword: false, isReport: true)
            let camera = Approvals.Dialog(id: "camera", app: nil, text: ["\u{201C}Terminal\u{201D} would like to access the camera."], buttons: ["Don\u{2019}t Allow", "Allow"], needsPassword: false)
            return [
                HostEvent(time: start - 93_000, kind: "report", message: crash.text[0], dialog: crash, ended: start - 92_700),
                HostEvent(time: start - 8_000, kind: "approval", message: camera.text[0], by: "iPad", dialog: camera, answer: "Don\u{2019}t Allow", ended: start - 7_960),
            ] + answers
        case "vega":
            return [
                HostEvent(time: start - 260_060, kind: "reboot", message: "Reboot started", by: "iPad"),
                HostEvent(time: start - 90_000, kind: "restart", service: "caddy.service", message: "caddy.service restarted", by: "iPad"),
            ]
        default:
            return []
        }
    }

    private func status(of host: String) -> HostStatus {
        let gibibyte: Int64 = 1 << 30
        let gigabyte: Int64 = 1_000_000_000
        let machine: (os: String, model: String, uptime: TimeInterval, cores: Int, cpu: ClosedRange<Double>, memory: (Int64, Int64), disk: (Int64, Int64)) = switch host {
        case "birdhouse": ("Debian GNU/Linux 13 (trixie)", "Raspberry Pi Zero 2 W Rev 1.0", 96_000, 4, 18...31, (gibibyte * 21 / 100, gibibyte / 2), (9 * gigabyte, 32 * gigabyte))
        case "studio": ("macOS 27.2", "Mac16,10", 1_900_000, 10, 4...12, (11 * gibibyte, 16 * gibibyte), (212 * gigabyte, 494 * gigabyte))
        case "notebook": ("macOS 27.2", "Mac15,6", 440_000, 11, 18...27, (12 * gibibyte, 18 * gibibyte), (318 * gigabyte, 494 * gigabyte))
        case "vega": ("openSUSE Leap 16.0", "ThinkCentre M720q", 260_000, 6, 3...9, (9 * gibibyte, 16 * gibibyte), (420 * gigabyte, 500 * gigabyte))
        default: ("Ubuntu 26.04 LTS", "ThinkCentre M720q", 1_120_000, 6, 8...22, (13 * gibibyte, 32 * gibibyte), (610 * gigabyte, 1_000 * gigabyte))
        }
        let cpu = Double.random(in: machine.cpu).rounded()

        return HostStatus(
            name: host, os: machine.os, model: machine.model, version: "0.3.0", bootId: "\(host)-\(reboots[host]?.description ?? "first")",
            bootTime: reboots[host].map { $0 + 8 } ?? start - machine.uptime, load1: cpu / 100 * Double(machine.cores), cpu: HostStatus.CPU(percent: cpu, cores: machine.cores, temperature: 38 + cpu / 2),
            memory: HostStatus.Usage(usedBytes: machine.memory.0, totalBytes: machine.memory.1),
            disk: HostStatus.Disk(path: "/", usedBytes: machine.disk.0, totalBytes: machine.disk.1),
            keysetVersion: 1, services: services(on: host, bootedAgo: machine.uptime), needsApproval: host == "studio" ? !dialogs.isEmpty : nil,
            battery: host == "notebook" ? HostStatus.Battery(percent: 69, state: "charging") : nil,
            networks: [HostStatus.Network(mac: "02:00:5e:10:20:30", address: "192.168.1.20/24", wakes: true)],
            traffic: HostStatus.Traffic(down: cpu * .random(in: 80_000...120_000), up: cpu * .random(in: 15_000...25_000))
        )
    }

    private func samples(of status: HostStatus, range: String?) -> [MetricSample] {
        let step: TimeInterval = range == "week" ? 300 : 60
        let count = range == "week" ? 2_016 : 1_440
        let cpu = status.cpu?.percent ?? 0
        let memory = 100 * Double(status.memory.usedBytes) / Double(status.memory.totalBytes)
        let disk = 100 * Double(status.disk.usedBytes) / Double(status.disk.totalBytes)

        return (1 - count...0).map { index in
            let time = Date(timeIntervalSince1970: (Date.now.timeIntervalSince1970 / step).rounded(.down) * step + Double(index) * step)
            let hour = time.timeIntervalSince1970 / 3_600
            let isBackingUp = (2..<2.5).contains(hour.truncatingRemainder(dividingBy: 24))
            let busy = min(cpu * (1 + 0.3 * sin(hour * .pi / 12)) + .random(in: 0...6) + (isBackingUp ? 45 : 0), 100)
            return MetricSample(
                time: time,
                cpu: busy,
                temperature: 38 + busy / 2,
                memory: min(memory + 3 * sin(hour / 4) + .random(in: 0...1), 100),
                disk: disk + 2 * Double(index) / Double(count),
                traffic: HostStatus.Traffic(down: busy * 100_000, up: busy * 20_000 + (isBackingUp ? 6_000_000 : 0))
            )
        }
    }

    private func processes(on host: String) -> RunningProcesses {
        let isMac = host == "notebook" || host == "studio"
        let apps: [(name: String, cpu: Double, megabytes: Int64)] = [
            ("Xcode", 14, 3_100), ("Safari", 6, 2_400), ("Photos", 3, 910), ("Music", 2, 420), ("Terminal", 1, 180), ("Mail", 0.6, 360), ("Messages", 0.2, 240), ("Calendar", 0.1, 150), ("Finder", 0.1, 130), ("Notes", 0, 120),
        ]
        let processes: [(name: String, cpu: Double, megabytes: Int64, user: String, service: String?, isProtected: Bool)] = isMac ? [
            ("swift-frontend", 5, 640, "tester", nil, false), ("WindowServer", 4, 780, "_windowserver", nil, true), ("transcode", 3, 310, "tester", nil, false), ("kernel_task", 2, 540, "root", nil, true),
            ("mds_stores", 1, 220, "root", nil, false), ("coreaudiod", 0.6, 45, "_coreaudiod", nil, false), ("fleet", 0.1, 28, "root", nil, true), ("sshd", 0, 9, "root", nil, true), ("zsh", 0, 5, "tester", nil, false),
        ] : [
            ("immich", 7, 1_200, "root", "immich-server.service", false), ("postgres", 3, 860, "root", "immich-postgres.service", false), ("granian", 2, 540, "root", "paperless.service", false), ("caddy", 1, 62, "root", "caddy.service", false),
            ("tailscaled", 0.4, 58, "root", "tailscaled.service", true), ("fleet", 0.1, 26, "fleet", "fleet-agent.service", true), ("systemd", 0, 14, "root", nil, true), ("sshd", 0, 8, "root", "sshd.service", true), ("bash", 0, 3, "ops", nil, false),
        ]

        let open = apps.enumerated().map { index, app in
            HostProcess(pid: 510 + index, start: start - 11_520, name: app.name, user: "tester", cpu: app.cpu * .random(in: 0.8...1.2), memoryBytes: app.megabytes * 1_000_000, service: nil, protected: false)
        }
        let running = processes.enumerated().map { index, process in
            HostProcess(pid: 610 + index, start: start - 96_000, name: process.name, user: process.user, cpu: process.cpu * .random(in: 0.8...1.2), memoryBytes: process.megabytes * 1_000_000, service: process.service, protected: process.isProtected)
        }
        return RunningProcesses(processes: ((isMac ? open : []) + running).filter { !ended.contains($0.pid) }, apps: isMac ? open.filter { !ended.contains($0.pid) } : nil)
    }

    private func services(on host: String, bootedAgo uptime: TimeInterval) -> [Service] {
        let units: [(id: String, kind: Service.Kind, group: Service.Group, image: String?, pod: String?)] = switch host {
        case "birdhouse":
            [("birdcam.service", .systemd, .services, nil, nil), ("feeder.service", .systemd, .services, nil, nil), ("sshd.service", .systemd, .system, nil, nil)]
        case "studio":
            [("com.example.timelapse", .launchd, .services, nil, nil), ("com.example.transcode", .launchd, .services, nil, nil), ("com.openssh.sshd", .launchd, .system, nil, nil)]
        case "vega":
            [
                ("nextcloud.service", .quadlet, .containers, "docker.io/library/nextcloud:32", nil),
                ("freshrss.service", .quadlet, .containers, "docker.io/freshrss/freshrss:latest", nil),
                ("backup.service", .systemd, .services, nil, nil),
                ("sshd.service", .systemd, .system, nil, nil),
            ]
        default:
            [
                ("caddy.service", .quadlet, .containers, "docker.io/library/caddy:latest", nil),
                ("paperless.service", .quadlet, .containers, "docker.io/paperlessngx/paperless-ngx:latest", nil),
                ("immich-server.service", .quadlet, .containers, "ghcr.io/immich-app/immich-server:release", "immich"),
                ("immich-postgres.service", .quadlet, .containers, "docker.io/library/postgres:18", "immich"),
                ("backup.service", .systemd, .services, nil, nil),
                ("tailscaled.service", .systemd, .system, nil, nil),
                ("sshd.service", .systemd, .system, nil, nil),
            ]
        }

        return units.map { unit in
            let fails = isFailing(unit.id, on: host)
            let since = [restarts["\(host)/\(unit.id)"], reboots[host].map { $0 + 8 }].compactMap(\.self).max() ?? (fails ? start - 1_260 : start - uptime)
            return Service(id: unit.id, kind: unit.kind, state: fails ? .failed : .running, since: since, restarts: fails ? 3 : 0, image: unit.image, group: unit.group, pod: unit.pod)
        }
    }

    private func logs(of service: String, on host: String) -> [LogLine] {
        let messages = messages(of: service, on: host)
        let end = isFailing(service, on: host) ? start - 1_260 : .now
        let lines = (0..<40).map { index in
            LogLine(time: end - Double(40 - index) * 41, priority: 6, message: messages[index % messages.count])
        }
        guard isFailing(service, on: host) else { return lines }

        return lines.suffix(6) + [
            LogLine(time: end - 4, priority: 4, message: "repository is already locked by PID 4121 on juno"),
            LogLine(time: end - 2, priority: 3, message: "unable to create lock in backend: the lock is 9 hours old"),
            LogLine(time: end - 1, priority: 3, message: "backup.service: Main process exited, code=exited, status=11/n/a"),
            LogLine(time: end, priority: 3, message: "backup.service: Failed with result 'exit-code'."),
        ]
    }

    private func messages(of service: String, on host: String) -> [String] {
        switch Service.displayName(of: service) {
        case "backup" where !isFailing(service, on: host) && host == "juno":
            ["removed a stale lock", "scanning /srv/documents", "scanning /srv/photos", "added 214 new files, 96 changed", "snapshot 7f3a91c2 saved"]
        case "backup":
            ["scanning /srv/documents", "scanning /srv/photos", "added 38 new files, 12 changed", "snapshot 0c52be18 saved"]
        case "caddy", "nextcloud", "freshrss":
            ["GET / 200 4ms", "GET /assets/app.js 304 1ms", "POST /api/session 200 38ms", "GET /favicon.ico 200 1ms", "certificate is valid for 61 more days"]
        case "paperless":
            ["Consuming invoice-december.pdf", "Detected document type invoice", "Document saved", "Checking mail accounts", "Nothing new to consume"]
        case "immich-server":
            ["Generated thumbnail for IMG_2041.HEIC", "Queued 12 assets for metadata extraction", "Metadata extraction finished", "Client connected"]
        case "immich-postgres":
            ["checkpoint starting: time", "checkpoint complete: wrote 42 buffers", "automatic vacuum of table \"assets\""]
        case "birdcam":
            ["Motion detected", "Saved clip of 14 s", "Great tit, 94 percent sure", "Camera temperature 31 °C"]
        case "feeder":
            ["Seed level 62 percent", "Perch sensor triggered", "Next check in 10 min"]
        case "com.example.timelapse":
            ["Captured frame 1841", "Captured frame 1842", "Exposure adjusted to 1/125"]
        case "com.example.transcode":
            ["Encoding garden-tour.mov", "Finished in 48 s", "Watching ~/Movies/Inbox"]
        default:
            ["Accepted publickey for ops", "Connection closed", "Health check passed"]
        }
    }
}
