import Foundation

struct HostSummary: Identifiable {
    let host: Host
    let model: DeviceModel?
    let health: HostHealth
    let status: HostStatus?
    let alerts: [HostAlert]
    let lastSeen: Date?
    let isReachable: Bool
    let isLoading: Bool

    var id: String { host.id }

    var isReporting: Bool {
        guard status != nil, isReachable else { return false }
        if case .failing = health { return true }
        return health == .ok || health == .needsApproval || health == .unknown
    }

    var lastSeenText: String? {
        lastSeen.map { "Last seen \(Duration.seconds(max(Date.now.timeIntervalSince($0), 1)).formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 1))) ago" }
    }

    // The watcher's alerts can still say that a host is away when it has just answered the app.
    private var alert: HostAlert? {
        alerts.first { !["unreachable", "needs-unlock"].contains($0.kind) }
    }

    var problem: String? {
        guard case .failing(1) = health else { return nil }

        guard let alert else {
            return status?.services.first { $0.state == .failed }.map { "\($0.name) failed" }
        }
        return alert.service.map { "\(Service.displayName(of: $0)) \(alert.kind == "crash-loop" ? "crash looping" : "failed")" } ?? alert.summary
    }

    var issue: String? {
        switch health {
        case .ok:
            return nil
        case .failing:
            let since = alert?.since ?? status?.services.first { $0.state == .failed }?.since
            guard let problem, let since else { return problem ?? health.title }
            return "\(problem) \(Duration.seconds(max(Date.now.timeIntervalSince(since), 1)).formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 1)))"
        case .offline:
            return lastSeenText ?? health.title
        case .needsApproval, .unreachable, .locked, .unlocking, .loggingIn, .asleep, .waking, .rebooting, .unknown:
            return health.title
        }
    }

    var spec: String? {
        guard let status else { return nil }

        // Linux reports less memory than the machine has, because the kernel keeps some for itself.
        let gibibytes = Double(status.memory.totalBytes) / 1_073_741_824
        let step = gibibytes < 1 ? 0.25 : gibibytes < 8 ? 1 : gibibytes <= 32 ? 2 : 4
        let nominal = (gibibytes / step).rounded(.up) * step
        let memory = nominal < 1 ? "\(Int(nominal * 1_024)) MB" : "\(Int(nominal)) GB"
        return status.cpu.map { "\($0.cores) \($0.cores == 1 ? "core" : "cores") · \(memory)" } ?? memory
    }

    var highDisk: String? {
        guard let status, isReporting, problem?.hasPrefix("Disk") != true else { return nil }

        let fraction = Double(status.disk.usedBytes) / Double(max(status.disk.totalBytes, 1))
        return fraction > 0.8 ? "Disk \(fraction.formatted(.percent.precision(.fractionLength(0))))" : nil
    }

    var highUsage: String? {
        guard let status else { return nil }

        let parts = [
            ("Disk", Double(status.disk.usedBytes) / Double(max(status.disk.totalBytes, 1))),
            ("Memory", Double(status.memory.usedBytes) / Double(max(status.memory.totalBytes, 1))),
        ].filter { $0.1 > 0.8 }
        return parts.isEmpty ? nil : parts.map { "\($0.0) \($0.1.formatted(.percent.precision(.fractionLength(0))))" }.joined(separator: ", ")
    }

    var link: URL? {
        let service = alerts.first { $0.service != nil }?.service ?? status?.services.first { $0.state == .failed }?.id
        let url = URL(string: "fleet://host")?.appending(path: host.name)
        guard case .failing(1) = health, let service else { return url }
        return url?.appending(components: "service", service)
    }
}

struct FleetHeadline {
    let health: HostHealth
    let title: String

    init(hosts: [(name: String, health: HostHealth)]) {
        let troubled = hosts.filter(\.health.needsAttention)
        let unreachable = troubled.filter { $0.health == .unreachable }
        let rebooting = hosts.filter { $0.health == .rebooting }

        if hosts.contains(where: { $0.health == .offline }) {
            health = .offline
            title = "Not connected"
        } else if let first = troubled.first, troubled.count == 1 {
            health = first.health
            title = "\(first.name) \(first.health == .needsApproval ? "needs approval" : first.health == .locked ? "locked" : unreachable.isEmpty ? "failing" : "unreachable")"
        } else if let first = troubled.first {
            health = unreachable.first?.health ?? first.health
            let isMixed = troubled.contains { [.needsApproval, .locked].contains($0.health) } || (!unreachable.isEmpty && unreachable.count < troubled.count)
            title = "\(troubled.count) \(isMixed ? "need attention" : unreachable.isEmpty ? "failing" : "unreachable")"
        } else if let first = rebooting.first {
            health = .rebooting
            title = rebooting.count == 1 ? "\(first.name) rebooting" : "\(rebooting.count) rebooting"
        } else if hosts.contains(where: { $0.health == .unknown }) {
            health = .unknown
            title = "Checking"
        } else {
            health = .ok
            title = "All OK"
        }
    }
}
