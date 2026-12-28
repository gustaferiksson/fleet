import Foundation

struct HostSummary: Identifiable {
    let host: Host
    let model: DeviceModel?
    let health: HostHealth
    let status: HostStatus?
    let alerts: [HostAlert]
    let lastSeen: Date?

    var id: String { host.id }

    var problem: String? {
        guard case .failing(1) = health else { return nil }

        guard let alert = alerts.first(where: { $0.kind != "unreachable" }) else {
            return status?.services.first { $0.state == .failed }.map { "\($0.name) failing" }
        }
        return alert.service.map { "\(Service.displayName(of: $0)) failing" } ?? alert.summary
    }

    var usage: String? { usage(above: 0) }

    var highUsage: String? { usage(above: 0.8) }

    private func usage(above threshold: Double) -> String? {
        guard let status else { return nil }

        let parts = [
            ("Disk", Double(status.disk.usedBytes) / Double(max(status.disk.totalBytes, 1))),
            ("Memory", Double(status.memory.usedBytes) / Double(max(status.memory.totalBytes, 1))),
        ].filter { $0.1 > threshold }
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
        let unreachable = hosts.filter { $0.health == .unreachable }
        let failing = hosts.compactMap { host -> (name: String, count: Int)? in
            guard case .failing(let count) = host.health else { return nil }
            return (host.name, count)
        }
        let rebooting = hosts.filter { $0.health == .rebooting }

        if let first = unreachable.first {
            health = .unreachable
            title = unreachable.count == 1 ? "\(first.name) unreachable" : "\(unreachable.count) hosts unreachable"
        } else if let first = failing.first {
            let total = failing.map(\.count).reduce(0, +)
            health = .failing(total)
            title = failing.count == 1 ? "\(total) failing on \(first.name)" : "\(total) failing on \(failing.count) hosts"
        } else if let first = rebooting.first {
            health = .rebooting
            title = rebooting.count == 1 ? "\(first.name) rebooting" : "\(rebooting.count) hosts rebooting"
        } else if hosts.contains(where: { $0.health == .unknown }) {
            health = .unknown
            title = "Checking"
        } else {
            health = .ok
            title = "All OK"
        }
    }
}
