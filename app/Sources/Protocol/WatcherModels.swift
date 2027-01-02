import CryptoKit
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
    var unlock: Host.Unlock? = nil
    let state: State
    let lastSeen: Date?
    let alerts: [HostAlert]

    var host: Host { Host(name: name, address: addr, spkiId: spki, group: group, device: device, quiet: quiet, label: label, unlock: unlock) }
}

// The request that last set a list on a watcher, or on the one it got the list from. A watcher that was broken into cannot sign one, so it cannot swap in a host of its own.
struct SignedList: Codable {
    let target: String?
    let key: String
    let time: Int
    let nonce: String
    let signature: String
    let body: Data

    func peers(path: String, from watcher: String, known: [String], trusting keys: [KeySet.Key]) -> [Peer]? {
        let target = target ?? watcher
        guard let signer = keys.first(where: { $0.id == key && $0.role == .action })?.publicKey,
              let raw = Data(base64Encoded: signature),
              let signature = try? P256.Signing.ECDSASignature(derRepresentation: raw),
              signer.isValidSignature(signature, for: Data(RequestSigning.signedString(target: target, method: "PUT", path: path, time: time, nonce: nonce, body: body).utf8)),
              let peers = try? JSONDecoder().decode([Peer].self, from: body)
        else { return nil }

        let listed = Set(peers.map(\.spki))
        let namesBoth = path == "/watchers" && listed.isSuperset(of: [watcher, target])
        return known.contains(target) || namesBoth ? peers : nil
    }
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
        if kind == "needs-unlock" { return "Locked" }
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

    static func merged(_ histories: [[HistoryEvent]]) -> [HistoryEvent] {
        histories.reduce(into: []) { events, history in
            var unmatched = events
            for event in history {
                if let match = unmatched.firstIndex(where: event.isSame) {
                    unmatched.remove(at: match)
                } else {
                    events.append(event)
                }
            }
        }
    }

    private func isSame(as other: HistoryEvent) -> Bool {
        resolved == other.resolved && isSameAlert(as: other)
    }

    func isSameAlert(as other: HistoryEvent) -> Bool {
        // Agents report disks and failed updates only every 10 min, so two watchers can notice one that far apart.
        let slack: TimeInterval = ["disk", "update-failed"].contains(kind) ? 660 : 120
        return host == other.host && kind == other.kind && service == other.service && abs(since.timeIntervalSince(other.since)) < slack
    }
}

struct WatcherHealth: Codable {
    let name: String
    let lastPoll: Date?
    let push: Bool?
    var keysetVersion: Int? = nil
}

struct WatcherEnrollment: Decodable {
    let name: String
    let key: KeySet.Key
}
