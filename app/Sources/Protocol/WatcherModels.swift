import Foundation

struct WatchedHost: Codable {
    enum State: String, Codable {
        case ok, degraded, unreachable, asleep, rebooting, unknown

        init(from decoder: any Decoder) throws {
            self = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
        }
    }

    let name: String
    let addr: String
    let spki: String
    let group: String?
    let device: String?
    let quiet: Bool?
    let label: String?
    let state: State
    let lastSeen: Date?
    let alerts: [HostAlert]

    var host: Host { Host(name: name, address: addr, spkiId: spki, group: group, device: device, quiet: quiet, label: label) }
}

struct HostAlert: Codable, Hashable {
    let kind: String
    let service: String?
    let detail: String?
    let since: Date

    var summary: String {
        let service = service ?? "A service"
        if kind == "service-failed" { return "\(service) failed" }
        if kind == "crash-loop" { return "\(service) is crash looping" }
        if kind == "unreachable" { return "Unreachable" }
        if kind == "rebooted" { return "Rebooted" }
        if kind == "needs-approval" { return "Needs approval" }
        if kind == "disk" { return "Disk \(detail ?? "") full" }
        if kind == "update-failed" { return "Update to \(detail ?? "a new version") failed" }
        return kind
    }
}

struct HistoryEvent: Codable, Hashable {
    let time: Date
    let host: String
    let kind: String
    let service: String?
    let message: String
    let resolved: Bool
    let since: Date
}

struct WatcherHealth: Codable {
    let name: String
    let primary: Bool
    let lastPoll: Date?
    let push: Bool?
}

struct WatcherEnrollment: Decodable {
    let name: String
    let key: KeySet.Key
}
